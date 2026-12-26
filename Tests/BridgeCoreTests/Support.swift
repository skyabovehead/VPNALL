import Foundation
import GuardCore
import os
@testable import BridgeCore

/// Подставной vpn-guard.sh: запоминает вызовы и отвечает заданными кодами.
final class FakeScript: GuardExecuting {
    struct State {
        var calls: [ScriptAction] = []
        var server: ServerName?
        var config: Data?
        var profileMode: ProfileMode?
        var codes: [ScriptAction: Int32] = [:]
        var failure: BridgeFailure?
        var gate: DispatchSemaphore?
        var isOn: Bool?
        var proxy: Bool?
    }
    static let onText = "Служба local.vpn-guard: загружена\nСлужба local.vpn-guard-watchdog: загружена\nРежим: closed (запуск), обновлён 0 с назад\nФайрвол: включён, правила совпадают\nЗапрет проверен пробным пакетом 0 с назад"
    static let offText = "ПЛОХО: служба local.vpn-guard НЕ загружена\nПЛОХО: служба local.vpn-guard-watchdog НЕ загружена"
    let state = OSAllocatedUnfairLock(uncheckedState: State())
    var calls: [ScriptAction] { state.withLock { $0.calls } }
    func setCode(_ code: Int32, for action: ScriptAction) { state.withLock { $0.codes[action] = code } }
    func setFailure(_ failure: BridgeFailure?) { state.withLock { $0.failure = failure } }
    func setGate(_ gate: DispatchSemaphore?) { state.withLockUnchecked { $0.gate = gate } }

    /// Ведёт себя как исправный vpn-guard: status подтверждает последнее on или off.
    func run(_ action: ScriptAction, server: ServerName?, config: Data?, profileMode: ProfileMode?, limit: TimeInterval?, cancellation: Cancellation, expected: Generation??) throws -> ScriptResult {
        if let expected, expected != generation() { throw BridgeError(.stateChanged) }
        let (code, failure, gate, isOn) = state.withLockUnchecked { state in
            state.calls.append(action)
            switch action {
            case .use: state.server = server
            case .on, .off: state.isOn = action == .on
            case .proxyOn, .proxyOff: state.proxy = action == .proxyOn
            case .profiles: state.profileMode = profileMode
            case .addServer: state.config = config
            case .removeServer: state.server = nil
            case .status, .test: break
            }
            return (state.codes[action] ?? 0, state.failure, state.gate, state.isOn ?? state.proxy.map { _ in true })
        }
        gate?.wait()
        if let failure { throw BridgeError(failure) }
        guard action == .status, let isOn else { return ScriptResult(exitCode: code, output: "вывод \(action.rawValue)") }
        if let mode = state.withLock({ $0.profileMode }) {
            let args = mode.arguments
            let profiles = "\nПрофиль с VPN: mac\nВариант профилей: \(args[0])\nВторой профиль: \(args.dropFirst().first ?? "не задан")"
            let status = isOn ? Self.onText : Self.offText + "\nПЛОХО: режим неизвестен, основная служба не работает"
            return ScriptResult(exitCode: isOn ? code : 1, output: status + profiles + "\nПрокси: выключен\nБыстрое переключение: выключено")
        }
        return ScriptResult(exitCode: code, output: (isOn ? Self.onText : Self.offText) + (state.withLock { $0.server }.map { "\nСервер VPN: \($0.text)" } ?? "")
            + (state.withLock { $0.proxy }.map { "\nПрокси: \($0 ? "включён" : "выключен")" } ?? ""))
    }

    /// Число выполненных on и off.
    func generation() -> Generation? { Generation(inode: 1, seconds: calls.filter(\.changesState).count, nanoseconds: 0) }
    func isBusy() -> Bool { false }
    func journal() throws -> String { "журнал" }
}

struct FakeAuthorization: AuthorizationChecking {
    var verdict = AuthorizationVerdict.granted
    func check(_ externalForm: Data) -> AuthorizationVerdict { externalForm.count == 32 ? verdict : .denied }
}

/// Временная папка с коротким путём: адрес Unix-сокета не длиннее 103 байт.
final class TemporaryDirectory: Sendable {
    let path: String
    init() throws {
        var template = Array("/private/tmp/vpnall.XXXXXX".utf8CString)
        guard mkdtemp(&template) != nil else { throw UnixSocket.Failure() }
        path = template.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
    }
    deinit { try? FileManager.default.removeItem(atPath: path) }
    func file(_ name: String) -> String { path + "/" + name }
    func write(_ text: String, to name: String) throws -> String {
        try text.write(toFile: file(name), atomically: true, encoding: .utf8)
        return file(name)
    }
}

let server = ServerName("NL-FREE-12")!
let ticket = Data(repeating: 7, count: 32)
let config = Data("[Interface]\nсекрет\n".utf8)

extension GuardExecuting {
    /// Для проверок, которым всё равно, какой сервер.
    func run(_ action: ScriptAction) throws -> ScriptResult {
        try run(action, server: action.needsServer ? server : nil, config: action == .addServer ? config : nil,
                profileMode: action == .profiles ? .second("family") : nil, limit: nil, cancellation: .never, expected: nil)
    }
}

func request(_ command: GuardCommand) -> BridgeRequest {
    BridgeRequest(command: command, authorization: command.needsPassword ? ticket : nil, server: command.needsServer ? server : nil,
                  config: command.needsConfig ? config : nil, profileMode: command.needsProfiles ? .second("family") : nil)!
}
