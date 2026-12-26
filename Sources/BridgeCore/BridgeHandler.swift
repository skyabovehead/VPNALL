import Foundation
import GuardCore
import os

/// Исполняет запросы.
///
/// - on и off не пересекаются: второй получает `busy`, а не ждёт очереди.
/// - status и diagnostics, которые пересеклись с on или off, тоже получают `busy`: они могли увидеть промежуточное состояние.
/// - on, off, use и profiles успешны, только если после них это подтвердил status, для on, use и profiles - дважды подряд.
/// - use во всём остальном ведёт себя как on: меняет состояние, не прерывается, пароля не требует.
/// - add-server и remove-server меняют только список. Их итог - код скрипта: он меняет либо всё, либо ничего.
/// - Начатые on и off не прерываются. Уход клиента и остановка моста отменяют только то, что ещё не запущено.
public final class BridgeHandler: Sendable {
    struct Timing: Sendable {
        /// Пароль, введённый позже, не считается: приложение могло уже перестать ждать.
        var authorization: TimeInterval = 120
        /// Сколько ждать подтверждения. Службе после on нужно время, чтобы проверить запрет.
        var confirmOn: TimeInterval = 45
        var confirmOff: TimeInterval = 15
        var confirmProxy: TimeInterval = 15
        var pollInterval: TimeInterval = 0.5
        /// Промежуток между двумя подтверждениями on: служба, которую ещё выгружают, поначалу выглядит живой.
        var confirmGap: TimeInterval = 3

        func confirm(_ command: GuardCommand) -> TimeInterval {
            switch command {
            case .off: confirmOff
            case .proxyOn, .proxyOff: confirmProxy
            default: confirmOn
            }
        }

        func worstCase(_ command: GuardCommand) -> TimeInterval {
            // Последняя проверка подтверждения укладывается в окно, но её ещё нужно завершить.
            let overrun = ScriptAction.status.worstCase - ScriptAction.status.timeout
            return switch command {
            case .status: ScriptAction.status.worstCase
            case .diagnostics: ScriptAction.test.worstCase
            case .journal: 1
            case .on: ScriptAction.on.worstCase + confirmOn + overrun
            case .use: ScriptAction.use.worstCase + confirmOn + overrun
            case .proxyOn, .proxyOff: ScriptAction.proxyOn.worstCase + confirmProxy + overrun
            case .profiles: authorization + ScriptAction.profiles.worstCase + confirmOn + overrun
            case .off: authorization + ScriptAction.off.worstCase + confirmOff + overrun
            case .addServer: authorization + ScriptAction.addServer.worstCase
            case .removeServer: ScriptAction.removeServer.worstCase
            }
        }
    }

    private struct State {
        var operating = false
        /// Растёт с каждым on и off.
        var generation = 0
        var askingPassword = false
    }

    private let script: any GuardExecuting
    private let authorization: any AuthorizationChecking
    private let timing: Timing
    private let clock: BridgeClock
    private let state = OSAllocatedUnfairLock(initialState: State())

    public convenience init(script: any GuardExecuting, authorization: any AuthorizationChecking) {
        self.init(script: script, authorization: authorization, timing: Timing())
    }

    init(script: any GuardExecuting, authorization: any AuthorizationChecking, timing: Timing, clock: BridgeClock = BridgeClock()) {
        self.script = script
        self.authorization = authorization
        self.timing = timing
        self.clock = clock
    }

    public func handle(_ request: BridgeRequest, cancellation: Cancellation = .never) -> BridgeResponse {
        do {
            switch request.command {
            case .status: return respond(.status, try observe(.status, cancellation))
            case .diagnostics: return respond(.diagnostics, try observe(.test, cancellation))
            case .journal: return BridgeResponse(command: .journal, output: try script.journal())
            case .on: return respond(.on, try change(.on, .on, cancellation))
            case .use: return respond(.use, try change(.use, .use, server: request.server, cancellation))
            case .proxyOn: return respond(.proxyOn, try change(.proxyOn, .proxyOn, cancellation))
            case .proxyOff: return respond(.proxyOff, try change(.proxyOff, .proxyOff, cancellation))
            case .off:
                let agreed = try authorize(request, cancellation)
                return respond(.off, try change(.off, .off, cancellation, expected: .some(agreed)))
            case .profiles:
                let agreed = try authorize(request, cancellation)
                return respond(.profiles, try change(.profiles, .profiles, profileMode: request.profileMode, cancellation, expected: .some(agreed)))
            case .addServer:
                let agreed = try authorize(request, cancellation)
                return respond(.addServer, try change(.addServer, .addServer, config: request.config, cancellation, expected: .some(agreed)))
            case .removeServer: return respond(.removeServer, try change(.removeServer, .removeServer, server: request.server, cancellation))
            }
        } catch let error as BridgeError {
            return BridgeResponse(command: request.command, failure: error.failure)
        } catch {
            return BridgeResponse(command: request.command, failure: .internalError)
        }
    }

    /// Окно пароля одно на всех. on в это время работает: включить защиту чужое окно мешать не должно.
    /// Возвращает поколение, которое было при открытии окна: согласие относится только к нему.
    private func authorize(_ request: BridgeRequest, _ cancellation: Cancellation) throws -> Generation? {
        guard let ticket = request.authorization else { throw BridgeError(.notAuthorized) }
        let allowed = state.withLock { state in
            if state.operating || state.askingPassword { return false }
            state.askingPassword = true
            return true
        }
        guard allowed else { throw BridgeError(.busy) }
        defer { state.withLock { $0.askingPassword = false } }
        // Незачем просить пароль для команды, которую всё равно отвергнем.
        if script.isBusy() { throw BridgeError(.busy) }
        let started = clock.elapsed(), generation = script.generation()
        switch authorization.check(ticket) {
        case .granted: break
        case .denied: throw BridgeError(.notAuthorized)
        case .rightMissing: throw BridgeError(.rightMissing)
        }
        // Окно пароля прервать нельзя, поэтому уместность команды проверяется после него.
        if cancellation.isCancelled() { throw BridgeError(.cancelled) }
        guard clock.elapsed() - started <= timing.authorization else { throw BridgeError(.authorizationExpired) }
        return generation
    }

    private func observe(_ action: ScriptAction, _ cancellation: Cancellation) throws -> ScriptResult {
        let before = state.withLock { $0.operating ? nil : $0.generation }
        guard let before else { throw BridgeError(.busy) }
        let result = try script.run(action, server: nil, config: nil, profileMode: nil, limit: nil, cancellation: cancellation, expected: nil)
        guard state.withLock({ $0.generation == before }) else { throw BridgeError(.busy) }
        return result
    }

    private func change(_ command: GuardCommand, _ action: ScriptAction, server: ServerName? = nil, config: Data? = nil,
                        profileMode: ProfileMode? = nil, _ cancellation: Cancellation,
                        expected: Generation?? = nil) throws -> ScriptResult {
        let allowed = state.withLock { state in
            if state.operating { return false }
            state.operating = true
            state.generation += 1
            return true
        }
        guard allowed else { throw BridgeError(.busy) }
        defer { state.withLock { $0.operating = false } }
        let started = clock.elapsed()
        let result = try script.run(action, server: server, config: config, profileMode: profileMode, limit: nil, cancellation: cancellation, expected: expected)
        // Ненулевой код приложение и так покажет как ошибку вместе с выводом скрипта.
        if result.exitCode == 0, command != .addServer, command != .removeServer { try confirm(command, server, profileMode, since: started, cancellation) }
        return result
    }

    private func confirm(_ command: GuardCommand, _ server: ServerName?, _ profileMode: ProfileMode?, since started: TimeInterval, _ cancellation: Cancellation) throws {
        let deadline = clock.uptime() + timing.confirm(command)
        var firstAt: TimeInterval?
        while true {
            if cancellation.isCancelled() { throw BridgeError(.cancelled) }
            let left = deadline - clock.uptime()
            guard left > 0 else { throw BridgeError(.unconfirmed) }
            // Сбой одной проверки ничего не доказывает: пробуем, пока есть время.
            if let result = try? script.run(.status, server: nil, config: nil, profileMode: nil, limit: left, cancellation: cancellation, expected: nil),
               GuardStatus(parsing: result.output, exitCode: result.exitCode)
                   .confirms(command, server: server, profileMode: profileMode, elapsed: clock.elapsed() - started) {
                // Второе подтверждение нужно там, где служба перезапускалась.
                if command != .on, command != .use, command != .profiles { return }
                if let firstAt, clock.uptime() - firstAt >= timing.confirmGap { return }
                firstAt = firstAt ?? clock.uptime()
            } else {
                firstAt = nil
            }
            Thread.sleep(forTimeInterval: min(timing.pollInterval, max(0, deadline - clock.uptime())))
        }
    }

    private func respond(_ command: GuardCommand, _ result: ScriptResult) -> BridgeResponse {
        BridgeResponse(command: command, exitCode: result.exitCode, output: result.output)
    }
}
