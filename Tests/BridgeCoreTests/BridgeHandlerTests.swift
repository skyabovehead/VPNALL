import Foundation
import GuardCore
import Testing
@testable import BridgeCore

@Suite struct BridgeHandlerTests {
    let script = FakeScript()

    private func makeHandler(_ verdict: AuthorizationVerdict = .granted) -> BridgeHandler {
        BridgeHandler(script: script, authorization: FakeAuthorization(verdict: verdict), timing: .quick)
    }

    @Test func commandsMapToFixedActions() {
        let handler = makeHandler()
        for command in [GuardCommand.status, .diagnostics, .on, .off] { #expect(handler.handle(request(command)).exitCode == 0) }
        #expect(script.calls == [.status, .test, .on, .status, .status, .off, .status])
        #expect(handler.handle(request(.journal)).output == "журнал")
    }

    @Test func useIsConfirmedByStatus() {
        let handler = makeHandler()
        _ = handler.handle(request(.on))
        #expect(handler.handle(request(.use)).exitCode == 0)
        #expect(script.calls == [.on, .status, .status, .use, .status, .status])
        #expect(script.state.withLock { $0.server } == server)
        script.setCode(1, for: .use)
        #expect(handler.handle(request(.use)).exitCode == 1)
    }

    @Test func proxyIsConfirmedByStatus() {
        let handler = makeHandler()
        #expect(handler.handle(request(.proxyOn)).exitCode == 0 && handler.handle(request(.proxyOff)).exitCode == 0)
        #expect(script.calls == [.proxyOn, .status, .proxyOff, .status])
        script.setCode(1, for: .proxyOn)
        #expect(handler.handle(request(.proxyOn)).exitCode == 1)
    }

    /// Пароль нужен для добавления, итог решает код скрипта, status не нужен.
    @Test func serversAreEditedOnce() {
        let handler = makeHandler()
        #expect(handler.handle(request(.addServer)).exitCode == 0 && handler.handle(request(.removeServer)).exitCode == 0)
        #expect(script.calls == [.addServer, .removeServer])
        #expect(script.state.withLock { $0.config } == config)
        script.setCode(1, for: .addServer)
        #expect(handler.handle(request(.addServer)).exitCode == 1)
        let denied = makeHandler(.denied)
        #expect(denied.handle(request(.addServer)).failure == .notAuthorized)
        #expect(script.calls.count == 3)
        #expect(denied.handle(request(.removeServer)).exitCode == 0)
    }

    /// off открывает сеть всем профилям, поэтому его вызывает только явная команда off.
    @Test func onlyOffOpensNetwork() {
        let handler = makeHandler()
        for command in GuardCommand.allCases where command != .off { _ = handler.handle(request(command)) }
        #expect(!script.calls.contains(.off))
    }

    @Test(arguments: [(AuthorizationVerdict.denied, BridgeFailure.notAuthorized), (.rightMissing, .rightMissing)])
    func offNeedsAuthorization(verdict: AuthorizationVerdict, failure: BridgeFailure) {
        let handler = makeHandler(verdict)
        #expect(handler.handle(request(.off)).failure == failure)
        #expect(handler.handle(request(.profiles)).failure == failure)
        #expect(script.calls.isEmpty)
        #expect(handler.handle(request(.on)).exitCode == 0)
    }

    @Test func profileChangeRequiresTwoConfirmations() {
        let handler = makeHandler()
        _ = handler.handle(request(.on))
        #expect(handler.handle(request(.profiles)).exitCode == 0)
        #expect(script.calls.suffix(3) == [.profiles, .status, .status])
        #expect(script.state.withLock { $0.profileMode } == .second("family"))
        script.setCode(1, for: .profiles)
        #expect(handler.handle(request(.profiles)).exitCode == 1)
        #expect(script.calls.last == .profiles)
    }

    @Test func failuresAreReported() {
        let handler = makeHandler()
        script.setCode(1, for: .off)
        #expect(handler.handle(request(.off)).exitCode == 1)
        script.setFailure(.timedOut)
        #expect(handler.handle(request(.on)).failure == .timedOut)
    }

    @Test func everythingButJournalIsBusyDuringAction() async {
        let handler = makeHandler(), gate = DispatchSemaphore(value: 0)
        script.setGate(gate)
        async let first = Task.detached { handler.handle(request(.on)) }.value
        while script.calls.isEmpty { await Task.yield() }
        script.setGate(nil)
        #expect(handler.handle(request(.off)).failure == .busy)
        #expect(handler.handle(request(.status)).failure == .busy)
        #expect(handler.handle(request(.diagnostics)).failure == .busy)
        #expect(handler.handle(request(.journal)).output == "журнал")
        gate.signal()
        #expect(await first.exitCode == 0)
        #expect(script.calls == [.on, .status, .status])
    }

    /// status начался до on, а закончился после: он мог увидеть середину.
    @Test func statusOverlappingActionIsDropped() async throws {
        let handler = makeHandler(), gate = DispatchSemaphore(value: 0)
        script.setGate(gate)
        async let old = background { handler.handle(request(.status)) }
        try await eventually { !self.script.calls.isEmpty }
        script.setGate(nil)
        #expect(handler.handle(request(.on)).exitCode == 0)
        gate.signal()
        #expect(await old.failure == .busy)
        #expect(handler.handle(request(.status)).exitCode == 0)
    }

    @Test(arguments: [GuardCommand.off, .profiles])
    func onePasswordWindowAndOnStillWorks(command: GuardCommand) async throws {
        let window = SlowAuthorization(), handler = BridgeHandler(script: script, authorization: window, timing: .quick)
        async let first = background { handler.handle(request(command)) }
        try await eventually { window.asked.isSet }
        #expect(handler.handle(request(.off)).failure == .busy)
        #expect(handler.handle(request(.on)).exitCode == 0)
        // R10: согласие давали до on, выключать по нему уже нельзя.
        window.answer.signal()
        #expect(await first.failure == .stateChanged)
        #expect(script.calls == [.on, .status, .status])
    }

    @Test(arguments: [GuardCommand.off, .profiles])
    func latePasswordOrLeftClientCannotChangeState(command: GuardCommand) async throws {
        let window = SlowAuthorization(), left = Flag()
        let handler = BridgeHandler(script: script, authorization: window, timing: .init(authorization: 0.05))
        async let late = background { handler.handle(request(command)) }
        try await eventually { window.asked.isSet }
        try await Task.sleep(for: .milliseconds(80))
        window.answer.signal()
        #expect(await late.failure == .authorizationExpired)
        left.set()
        window.answer.signal()
        #expect(handler.handle(request(command), cancellation: left.cancellation).failure == .cancelled)
        #expect(script.calls.isEmpty)
    }

    /// R8: Mac спал 5 минут. Срок пароля идёт и во сне.
    @Test func passwordExpiresDuringSleep() async throws {
        let window = SlowAuthorization(), slept = Flag()
        var clock = BridgeClock()
        clock.elapsed = { MonotonicClock.now() + (slept.isSet ? 300 : 0) }
        let handler = BridgeHandler(script: script, authorization: window, timing: .quick, clock: clock)
        async let answer = background { handler.handle(request(.off)) }
        try await eventually { window.asked.isSet }
        slept.set()
        window.answer.signal()
        #expect(await answer.failure == .authorizationExpired)
        #expect(script.calls.isEmpty)
    }

    /// Иначе приложение отключится первым и этим прервёт ещё живую команду.
    @Test(arguments: GuardCommand.allCases)
    func clientWaitsLongerThanBridgeWorks(command: GuardCommand) {
        #expect(command.timeout > BridgeHandler.Timing().worstCase(command))
    }
}

/// Окно пароля, которое ждёт ответа.
final class SlowAuthorization: AuthorizationChecking {
    let asked = Flag(), answer = DispatchSemaphore(value: 0)
    func check(_ externalForm: Data) -> AuthorizationVerdict { asked.set(); answer.wait(); return .granted }
}

extension BridgeHandler.Timing {
    static let quick = Self(pollInterval: 0.01, confirmGap: 0)
}
