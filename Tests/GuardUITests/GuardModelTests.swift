import Foundation
import GuardCore
import Testing
@testable import GuardUI

/// Отвечает по очереди заготовленными ответами и умеет задержать ответ.
actor FakeService: GuardService {
    private(set) var sent: [GuardCommand] = []
    private(set) var servers: [ServerName?] = []
    private var replies: [GuardCommand: Result<BridgeResponse, GuardError>] = [:]
    private var held: [CheckedContinuation<Void, Never>] = []
    private var holding = false

    func reply(to command: GuardCommand, _ result: Result<BridgeResponse, GuardError>) { replies[command] = result }
    func hold() { holding = true }
    func release() { holding = false; held.forEach { $0.resume() }; held = [] }
    var waiting: Int { held.count }

    func send(_ command: GuardCommand, server: ServerName?) async throws -> BridgeResponse {
        sent.append(command)
        servers.append(server)
        let result = replies[command]
        if holding { await withCheckedContinuation { held.append($0) } }
        return try result?.get() ?? BridgeResponse(command: command, exitCode: 0)
    }
}

@MainActor @Suite struct GuardModelTests {
    final class Clock { var now: TimeInterval = 100 }
    let clock = Clock()
    let service = FakeService()

    private func makeModel(_ paths: Set<String> = [InstallationProbe.guardDirectory, BridgeProtocol.socketPath], forceDemo: Bool = false) -> GuardModel {
        GuardModel(live: service, demo: DemoGuardService(delay: .zero), forceDemo: forceDemo,
                   installation: { InstallationProbe { paths.contains($0) } }, clock: { [clock] in clock.now })
    }

    @Test func startSource() {
        #expect(makeModel([]).ui.source == .demo)
        #expect(makeModel([InstallationProbe.guardDirectory]).ui.source == .live)
        #expect(makeModel().ui.source == .live)
        #expect(makeModel(forceDemo: true).ui.source == .demo)
    }

    @Test func demoWorksWithoutInstallationAndNeverCallsBridge() async {
        let model = makeModel([])
        await model.tick()
        #expect(model.ui.indicator == .closed)
        model.ask(.off)
        await model.perform(.off)
        #expect(model.ui.title == "Защита выключена")
        await model.perform(.on)
        #expect(model.ui.indicator == .open)
        model.ask(.on)
        await model.perform(.on)
        #expect(model.ui.indicator == .closed)
        await model.select(.failed)
        #expect(model.ui.indicator == .failed)
        #expect(await service.sent.isEmpty)
    }

    @Test func liveWithoutBridgeIsUnknown() async {
        let model = makeModel([InstallationProbe.guardDirectory])
        await model.tick()
        #expect(model.ui.indicator == .unknown)
        #expect(model.ui.refreshError == .bridgeNotInstalled)
        model.ask(.on)
        await model.perform(.on)
        #expect(await service.sent.isEmpty)
    }

    @Test func liveModeWithoutInstallationExplainsItself() async {
        let model = makeModel([])
        await model.select(.live)
        #expect(model.ui.refreshError == .guardNotInstalled)
        #expect(model.ui.indicator == .unknown)
        #expect(model.ui.subtitle == "vpn-guard не установлен")
        #expect(model.ui.refreshError?.hint?.contains("требуется установка") == true)
    }

    @Test func pollingInterval() async {
        await service.reply(to: .status, .success(statusResponse(tunnelText)))
        let model = makeModel()
        await model.tick()
        clock.now += GuardModel.visibleInterval
        await model.tick()
        #expect(await service.sent.count == 1)
        model.isVisible = true
        await model.tick()
        #expect(await service.sent.count == 2)
        clock.now += GuardModel.visibleInterval
        await model.tick()
        #expect(await service.sent.count == 3)
    }

    @Test func actionThenFreshStatus() async {
        await service.reply(to: .status, .success(statusResponse(tunnelText)))
        let model = makeModel()
        await model.tick()
        await service.reply(to: .status, .success(statusResponse(offText, code: 1)))
        await model.perform(.off)
        #expect(await service.sent == [.status])
        model.ask(.off)
        await model.perform(.off)
        #expect(await service.sent == [.status, .off, .status])
        #expect(model.ui.title == "Защита выключена")
    }

    @Test func chosenServerReachesBridge() async throws {
        let server = try #require(ServerName("NL-12"))
        await service.reply(to: .status, .success(statusResponse(tunnelText + "Сервер VPN: US-MA-301\nМожно выбрать: NL-12\n")))
        let model = makeModel()
        await model.tick()
        model.ask(.use, server: server)
        await model.perform(.use)
        #expect(await service.sent == [.status, .use, .status])
        #expect(await service.servers == [nil, server, nil])
        // Старый выбор не цепляется к другим командам.
        model.ask(.off)
        await model.perform(.off)
        #expect(await service.servers == [nil, server, nil, nil, nil])
    }

    @Test func demoServerKeepsScenario() async throws {
        let model = makeModel([])
        await model.tick()
        await model.select(.closed)
        model.ask(.use, server: try #require(model.ui.switchableServers.first))
        await model.perform(.use)
        #expect(model.scenario == .closed && model.ui.title == "Интернет закрыт")
    }

    @Test func failedActionKeepsErrorAfterRefresh() async {
        await service.reply(to: .status, .success(statusResponse(tunnelText)))
        await service.reply(to: .off, .failure(.rejected(.notAuthorized)))
        let model = makeModel()
        await model.tick()
        model.ask(.off)
        await model.perform(.off)
        #expect(model.ui.actionError == .rejected(.notAuthorized))
        #expect(model.ui.indicator == .closed)
        model.dismissError()
        #expect(model.ui.actionError == nil)
    }

    @Test func timedOutActionWarnsAboutPartialResult() async {
        await service.reply(to: .status, .success(statusResponse(offText, code: 1)))
        await service.reply(to: .on, .failure(.timedOut))
        let model = makeModel()
        await model.tick()
        model.ask(.on)
        await model.perform(.on)
        #expect(model.ui.actionError == .rejected(.timedOut))
        #expect(model.ui.actionError?.hint?.contains("частично") == true)
    }

    @Test(arguments: [GuardError.malformedResponse, .io("обрыв"), .rejected(.unconfirmed)])
    func brokenAnswerIsNotSuccess(error: GuardError) async {
        await service.reply(to: .status, .success(statusResponse(tunnelText)))
        await service.reply(to: .off, .failure(error))
        let model = makeModel()
        await model.tick()
        model.ask(.off)
        await model.perform(.off)
        #expect(model.ui.actionError == .rejected(.unconfirmed))
    }

    /// Ответ, запрошенный до действия, приходит после него и не должен показать старое «закрыто».
    @Test func lateStatusIsDropped() async {
        await service.reply(to: .status, .success(statusResponse(tunnelText)))
        let model = makeModel()
        await model.tick()
        await service.hold()
        let late = Task { await model.refresh() }
        while await service.waiting < 1 { await Task.yield() }
        model.ask(.off)
        let action = Task { await model.perform(.off) }
        while await service.waiting < 2 { await Task.yield() }
        await service.reply(to: .status, .success(statusResponse(offText, code: 1)))
        await service.release()
        await late.value
        await action.value
        #expect(model.ui.indicator != .closed)
        await model.tick()
        #expect(model.ui.title == "Защита выключена")
    }

    @Test func detailsLoadPerTab() async {
        await service.reply(to: .status, .success(statusResponse(tunnelText)))
        await service.reply(to: .journal, .success(BridgeResponse(command: .journal, output: "строка журнала")))
        await service.reply(to: .diagnostics, .failure(.timedOut))
        let model = makeModel()
        await model.loadDetails()
        #expect(model.detailText == tunnelText)
        model.tab = .journal
        await model.loadDetails()
        #expect(model.detailText == "строка журнала")
        model.tab = .diagnostics
        await model.loadDetails()
        #expect(model.detailError == .timedOut)
        #expect(model.detailText.contains(BridgeProtocol.socketPath))
        #expect(!model.detailLoading)
    }
}
