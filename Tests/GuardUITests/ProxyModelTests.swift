import Foundation
import GuardCore
import ProxyRelay
import Testing
import os
@testable import GuardUI

final class MemoryStore: ProxyStoring {
    private let value: OSAllocatedUnfairLock<ProxySettings?>
    private let isBroken: Bool
    init(_ settings: ProxySettings? = nil, isBroken: Bool = false) { value = .init(initialState: settings); self.isBroken = isBroken }
    func load() throws -> ProxySettings? { if isBroken { throw CocoaError(.fileReadNoPermission) }; return value.withLock { $0 } }
    func save(_ settings: ProxySettings) throws { if isBroken { throw CocoaError(.fileWriteNoPermission) }; value.withLock { $0 = settings } }
    func delete() throws { value.withLock { $0 = nil } }
}

/// Общий журнал посредника и моста: важен порядок их действий.
final class Steps: Sendable {
    private let list = OSAllocatedUnfairLock<[String]>(initialState: [])
    func add(_ step: String) { list.withLock { $0.append(step) } }
    var all: [String] { list.withLock { $0 } }
}

final class FakeRelay: ProxyRelaying {
    let steps: Steps, isPortBusy: Bool
    init(_ steps: Steps = Steps(), isPortBusy: Bool = false) { self.steps = steps; self.isPortBusy = isPortBusy }
    func begin() async throws { if isPortBusy { throw POSIXError(.EADDRINUSE) }; steps.add("посредник") }
    func stop() { steps.add("стоп") }
}

extension UserDefaults {
    /// Живёт только в памяти этого процесса.
    static func temporary() -> UserDefaults { MemoryDefaults(suiteName: "vpnall.tests")! }
}
private final class MemoryDefaults: UserDefaults, @unchecked Sendable {
    private var values: [String: Bool] = [:]
    override func set(_ value: Bool, forKey key: String) { values[key] = value }
    override func bool(forKey key: String) -> Bool { values[key] ?? false }
}

/// Мост, который помнит настройку прокси и отдаёт её в status.
actor ProxyBridge: GuardService {
    var proxy = "выключен", text = tunnelText, refusal: BridgeFailure?
    let steps: Steps
    init(_ steps: Steps) { self.steps = steps }
    func set(proxy: String? = nil, text: String? = nil) { self.proxy = proxy ?? self.proxy; self.text = text ?? self.text }
    func refuse(_ failure: BridgeFailure?) { refusal = failure }

    func send(_ command: GuardCommand, server: ServerName?) async throws -> BridgeResponse {
        switch command {
        case .proxyOn, .proxyOff:
            steps.add(command.rawValue)
            if let refusal { throw GuardError.rejected(refusal) }
            proxy = command == .proxyOn ? "включён" : "выключен"
        default: break
        }
        return BridgeResponse(command: command, exitCode: 0, output: command == .status ? text + "Прокси: \(proxy)\n" : "")
    }
}

@MainActor @Suite struct ProxyModelTests {
    final class Clock { var now: TimeInterval = 100 }
    final class Box { var check: ProxyFailure?; var isPortBusy = false; var report: (@Sendable (ProxyFailure?) -> Void)? }
    let clock = Clock(), steps = Steps(), preferences = UserDefaults.temporary(), box = Box()
    let bridge: ProxyBridge
    let settings: ProxySettings

    init() throws {
        bridge = ProxyBridge(steps)
        settings = try ProxySettings(kind: .socks5, host: "192.0.2.10", port: "1080", user: "u", password: "secret")
    }

    private func make(saved: Bool = true, wanted: Bool = false, store: MemoryStore? = nil) async -> (GuardModel, ProxyModel) {
        let paths: Set<String> = [InstallationProbe.guardDirectory, BridgeProtocol.socketPath]
        let model = GuardModel(live: bridge, installation: { InstallationProbe { paths.contains($0) } }, clock: { [clock] in clock.now })
        preferences.set(saved, forKey: ProxyModel.savedKey)
        preferences.set(wanted, forKey: ProxyModel.wantedKey)
        let failure = box.check
        let proxy = ProxyModel(model: model, store: store ?? MemoryStore(saved ? settings : nil), preferences: preferences, check: { [steps] _ in steps.add("проверка"); return failure },
                               makeRelay: { [steps, box] in box.report = $1; return FakeRelay(steps, isPortBusy: box.isPortBusy) })
        await model.refresh()
        await settle(proxy)
        return (model, proxy)
    }

    /// Дать отработать задачам, которые запустило изменение экрана.
    private func settle(_ proxy: ProxyModel) async {
        for _ in 0..<50 { await Task.yield() }
        while proxy.work != nil { await Task.yield() }
        for _ in 0..<50 { await Task.yield() }
    }

    @Test func savingChecksThenTurnsOn() async {
        let (_, proxy) = await make(saved: false)
        #expect(proxy.saved == nil && steps.all.isEmpty)
        proxy.edit()
        proxy.draft.host = "socks5://u:secret@192.0.2.10:1080"
        await proxy.save()
        #expect(proxy.saved == settings && proxy.isWanted && !proxy.isEditing && proxy.notice == nil)
        // Сначала живой посредник, потом настройка, которая к нему ведёт.
        #expect(steps.all == ["проверка", "посредник", "proxy-on"])
        #expect(proxy.subtitle == "SOCKS5, 192.0.2.10:1080")
        // Пароль на экран и в черновик после сохранения не попадает.
        #expect(proxy.draft == ProxyDraft() && !proxy.subtitle.contains("secret"))
    }

    @Test func turningOffRemovesSettingFirst() async {
        let (_, proxy) = await make()
        await proxy.turnOn()
        await proxy.turnOff()
        #expect(steps.all.suffix(2) == ["proxy-off", "стоп"] && !proxy.isWanted)
        #expect(proxy.subtitle == "Выключен, 192.0.2.10:1080")
    }

    @Test(arguments: [ProxyFailure.unreachable, .silent, .badLogin, .notAProxy, .siteRefused])
    func badProxyIsNotTurnedOn(failure: ProxyFailure) async {
        box.check = failure
        let (_, proxy) = await make()
        await proxy.turnOn()
        #expect(steps.all == ["проверка"] && !proxy.isWanted && proxy.notice != nil)
    }

    @Test func busyPortIsReported() async {
        box.isPortBusy = true
        let (_, proxy) = await make()
        await proxy.turnOn()
        #expect(!steps.all.contains("proxy-on") && !proxy.isWanted && proxy.notice?.contains("17895") == true)
    }

    @Test func bridgeRefusalStopsRelay() async {
        let (_, proxy) = await make()
        await bridge.refuse(.badRequest)
        await proxy.turnOn()
        #expect(steps.all == ["проверка", "посредник", "proxy-on", "стоп"] && !proxy.isWanted && proxy.notice != nil)
    }

    /// Не убралась настройка - посредник обязан жить, иначе у программ не было бы сети. Потом попытка повторяется.
    @Test func failedTurnOffKeepsRelay() async {
        let (model, proxy) = await make()
        await proxy.turnOn()
        await bridge.refuse(.busy)
        await proxy.turnOff()
        #expect(!steps.all.contains("стоп") && proxy.notice != nil)
        await bridge.refuse(nil)
        await model.refresh(); await settle(proxy)
        #expect(!steps.all.contains("стоп"))
        clock.now += ProxyModel.retryDelay + 1
        await model.refresh(); await settle(proxy)
        #expect(steps.all.suffix(2) == ["proxy-off", "стоп"] && proxy.notice == nil)
    }

    @Test func waitsForVPNAndReturnsWithIt() async {
        await bridge.set(text: tunnelText.replacingOccurrences(of: "tunnel (VPN через utun9)", with: "closed (жду Wi-Fi)"))
        let (model, proxy) = await make()
        await proxy.turnOn()
        #expect(steps.all.isEmpty && proxy.isWanted && proxy.subtitle == "Включится вместе с VPN")
        await bridge.set(text: tunnelText)
        await model.refresh(); await settle(proxy)
        #expect(steps.all == ["проверка", "посредник", "proxy-on"])
        // Защиту выключили и включили снова: настройка пропала, приложение её возвращает уже без проверки.
        await bridge.set(proxy: "выключен")
        clock.now += 1
        await model.refresh(); await settle(proxy)
        #expect(steps.all == ["проверка", "посредник", "proxy-on", "proxy-on"])
    }

    @Test func restoredAtLaunchAndForgottenNever() async {
        let (_, proxy) = await make(wanted: true)
        #expect(steps.all == ["посредник", "proxy-on"] && proxy.isWanted)
        await proxy.quit()
        #expect(steps.all.suffix(2) == ["proxy-off", "стоп"])
        #expect(preferences.bool(forKey: ProxyModel.wantedKey))
    }

    /// Приложение упало, настройка осталась, а прокси больше не нужен.
    @Test func leftoverSettingIsRemoved() async {
        await bridge.set(proxy: "включён")
        _ = await make(saved: false)
        #expect(steps.all == ["proxy-off"])
    }

    @Test func foreignProxyAndOldGuard() async {
        for (text, word) in [("в macOS стоит другой", "другой прокси"), ("не проверить", "Обнови")] {
            await bridge.set(proxy: text)
            let (_, proxy) = await make()
            await proxy.turnOn()
            #expect(proxy.notice?.contains(word) == true && !proxy.isWanted)
        }
        #expect(steps.all.isEmpty)
    }

    @Test func brokenProxyIsShownAndForgiven() async {
        let (_, proxy) = await make()
        await proxy.turnOn()
        box.report?(.unreachable); box.report?(.unreachable)
        await settle(proxy)
        #expect(proxy.notice == nil)
        box.report?(.unreachable)
        await settle(proxy)
        #expect(proxy.notice?.contains("не отвечает") == true && proxy.isWanted)
        box.report?(nil)
        await settle(proxy)
        #expect(proxy.notice == nil)
    }

    @Test func healthNeedsProof() {
        var health = ProxyHealth(at: 0)
        func changes(_ failure: ProxyFailure?, _ times: [TimeInterval]) -> [Bool] { times.map { health.note(failure, at: $0) } }
        // Только что всё работало: молчание десятка сайтов ничего не значит.
        #expect(changes(nil, [100]) == [false])
        #expect(!changes(.silent, Array(repeating: 120, count: 10)).contains(true))
        // Давно ни одного удачного соединения - значит, молчит сам прокси.
        #expect(changes(.silent, [146, 147]) == [true, false])
        // Отказ открыть сайт доказывает, что прокси жив.
        #expect(changes(.siteRefused, [148]) == [true] && changes(nil, [149]) == [false])
        // Ясная поломка видна сразу после трёх подряд.
        #expect(changes(.unreachable, [150, 150, 150]) == [false, false, true])
    }

    @Test func formReportsMistakes() async {
        let store = MemoryStore(isBroken: true)
        let (_, proxy) = await make(saved: false, store: store)
        proxy.edit()
        for (host, port, user, word) in [("a b", "1", "", "адрес"), ("a.com", "x", "", "порт"), ("a.com", "1", "a:b", "логин"), ("a.com", "1", "", "Связка")] {
            (proxy.draft.host, proxy.draft.port, proxy.draft.user) = (host, port, user)
            await proxy.save()
            #expect(proxy.problem?.contains(word) == true && proxy.isEditing && proxy.saved == nil)
        }
        #expect(steps.all.isEmpty)
    }

    @Test func removingForgetsPassword() async throws {
        let store = MemoryStore(settings)
        let (_, proxy) = await make(store: store)
        await proxy.turnOn()
        await proxy.remove()
        #expect(try store.load() == nil && proxy.saved == nil && steps.all.suffix(2) == ["proxy-off", "стоп"])
        #expect(!preferences.bool(forKey: ProxyModel.savedKey))
    }

    @Test func demoHasNoProxy() async {
        let (model, proxy) = await make()
        await model.select(.demo)
        await proxy.turnOn()
        #expect(!proxy.isAvailable && steps.all.isEmpty)
    }
}
