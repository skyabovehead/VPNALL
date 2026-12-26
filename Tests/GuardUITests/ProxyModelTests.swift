import Foundation
import GuardCore
import ProxyRelay
import Testing
import os
@testable import GuardUI

final class MemoryStore: ProxyStoring {
    private let value: OSAllocatedUnfairLock<[SavedProxy]>
    private let isBroken: Bool
    init(_ proxies: [SavedProxy] = [], isBroken: Bool = false) { value = .init(initialState: proxies); self.isBroken = isBroken }
    func load() throws -> [SavedProxy] { value.withLock { $0 } }
    func save(_ proxies: [SavedProxy]) throws { if isBroken { throw CocoaError(.fileWriteNoPermission) }; value.withLock { $0 = proxies } }
}

/// Связка ключей прежней версии. nil: macOS не отдаёт запись.
final class OldStore: OldProxyStoring {
    private let value: OSAllocatedUnfairLock<ProxySettings?>
    init(_ settings: ProxySettings? = nil) { value = .init(initialState: settings) }
    func load() throws -> ProxySettings? { guard let settings = value.withLock({ $0 }) else { throw CocoaError(.userCancelled) }; return settings }
    func delete() throws { value.withLock { $0 = nil } }
    var isEmpty: Bool { value.withLock { $0 == nil } }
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
    var traffic: Traffic { count.withLock { $0 } }
    let count = OSAllocatedUnfairLock(initialState: Traffic())
}

extension UserDefaults {
    /// Живёт только в памяти этого процесса.
    static func temporary() -> UserDefaults { MemoryDefaults(suiteName: "vpnall.tests")! }
}
private final class MemoryDefaults: UserDefaults, @unchecked Sendable {
    private var values: [String: Any] = [:]
    override func set(_ value: Bool, forKey key: String) { values[key] = value }
    override func set(_ value: Any?, forKey key: String) { values[key] = value }
    override func bool(forKey key: String) -> Bool { values[key] as? Bool ?? false }
    override func string(forKey key: String) -> String? { values[key] as? String }
}

/// Мост, который помнит настройку прокси и отдаёт её в status.
actor ProxyBridge: GuardService {
    var proxy = "выключен", text = tunnelText, refusal: BridgeFailure?, refusals = Int.max
    let steps: Steps
    init(_ steps: Steps) { self.steps = steps }
    func set(proxy: String? = nil, text: String? = nil) { self.proxy = proxy ?? self.proxy; self.text = text ?? self.text }
    private var isSilent = false
    func fallSilent() { isSilent = true }
    func refuse(_ failure: BridgeFailure?, times: Int = .max) { refusal = failure; refusals = times }

    func send(_ command: GuardCommand, server: ServerName?, config: Data?, profileMode: ProfileMode?) async throws -> BridgeResponse {
        if isSilent { throw GuardError.timedOut }
        switch command {
        case .proxyOn, .proxyOff:
            steps.add(command.rawValue)
            if let refusal, refusals > 0 { refusals -= 1; throw GuardError.rejected(refusal) }
            proxy = command == .proxyOn ? "включён" : "выключен"
        default: break
        }
        return BridgeResponse(command: command, exitCode: 0, output: command == .status ? text + "Прокси: \(proxy)\n" : "")
    }
}

@MainActor @Suite struct ProxyModelTests {
    final class Clock { var now: TimeInterval = 100 }
    @MainActor final class Box { var check: ProxyFailure?; var isPortBusy = false; let gate = Gate(); var report: (@Sendable (ProxyFailure?) -> Void)? }
    let clock = Clock(), steps = Steps(), preferences = UserDefaults.temporary(), box = Box()
    let bridge: ProxyBridge
    let settings: ProxySettings, item: SavedProxy, other: SavedProxy

    init() throws {
        bridge = ProxyBridge(steps)
        settings = try ProxySettings(kind: .socks5, host: "192.0.2.10", port: "1080", user: "u", password: "secret")
        item = SavedProxy(settings, remembersPassword: true)
        other = SavedProxy(try ProxySettings(kind: .http, host: "192.0.2.20", port: "8080", user: "", password: ""), remembersPassword: false)
    }

    private func make(saved: Bool = true, wanted: Bool = false, store: MemoryStore? = nil, old: OldStore? = nil) async -> (GuardModel, ProxyModel) {
        let paths: Set<String> = [InstallationProbe.guardDirectory, BridgeProtocol.socketPath]
        let model = GuardModel(service: bridge, installation: { InstallationProbe { paths.contains($0) } }, clock: { [clock] in clock.now })
        preferences.set(old != nil, forKey: ProxyModel.oldKey)
        preferences.set(wanted, forKey: ProxyModel.wantedKey)
                let proxy = ProxyModel(model: model, store: store ?? MemoryStore(saved ? [item] : []), old: old ?? OldStore(), preferences: preferences, check: { [steps, box] _ in steps.add("проверка"); await box.gate.wait(); return await box.check },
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
        #expect(proxy.current == nil && steps.all.isEmpty)
        proxy.edit()
        proxy.draft.host = "socks5://u:secret@192.0.2.10:1080"
        await proxy.save(connect: true)
        #expect(proxy.current?.settings == settings && proxy.isWanted && !proxy.isEditing && proxy.notice == nil)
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

    /// Мост занят сменой страны: выход ждёт его, а не бросает настройку без посредника.
    @Test func quitWaitsForBusyBridge() async {
        let (_, proxy) = await make(wanted: true)
        await bridge.refuse(.busy, times: 2)
        await proxy.quit()
        #expect(steps.all == ["посредник", "proxy-on", "proxy-off", "proxy-off", "proxy-off", "стоп"])
    }

    /// Прочий отказ повтором не исправить.
    @Test func quitDoesNotRepeatOtherFailures() async {
        let (_, proxy) = await make(wanted: true)
        await bridge.refuse(.guardMissing)
        await proxy.quit()
        #expect(steps.all.suffix(3) == ["proxy-on", "proxy-off", "стоп"])
    }

    /// Защиту выключили или открыт обычный интернет: на прокси мимо VPN посредник не ходит, а желание остаётся.
    @Test(arguments: [offText, openText])
    func relayStopsWithoutVPN(text: String) async {
        let (model, proxy) = await make(wanted: true)
        await bridge.set(proxy: "выключен", text: text)
        await model.refresh(); await settle(proxy)
        #expect(steps.all == ["посредник", "proxy-on", "стоп"] && proxy.isWanted)
        await bridge.set(text: tunnelText)
        await model.refresh(); await settle(proxy)
        #expect(steps.all.suffix(2) == ["посредник", "proxy-on"])
    }

    /// Все профили через VPN: прокси не включается ни сам, ни рукой.
    @Test func allAccountsModeExcludesProxy() async {
        let all = tunnelText + "Профиль с VPN: mac\nВторой профиль: не задан\nВариант профилей: all\n"
        await bridge.set(text: all)
        let (model, proxy) = await make(wanted: true)
        await proxy.turnOn()
        #expect(steps.all.isEmpty && !proxy.isAvailable && proxy.isExcluded && proxy.subtitle.contains("все профили"))
        await bridge.set(text: tunnelText)
        await model.refresh(); await settle(proxy)
        #expect(steps.all == ["посредник", "proxy-on"])
        await bridge.set(proxy: "выключен", text: all)
        await model.refresh(); await settle(proxy)
        #expect(steps.all.last == "стоп" && proxy.isWanted)
    }

    /// Приложение упало, настройка осталась, а прокси больше не нужен.
    @Test func leftoverSettingIsRemoved() async {
        await bridge.set(proxy: "включён")
        _ = await make(saved: false)
        #expect(steps.all == ["proxy-off"])
    }

    @Test func foreignProxyAndOldGuard() async {
        for (text, word) in [("в macOS стоит другой", "другой прокси"), ("не проверить", "Повтори через минуту")] {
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
        for (host, port, user, word) in [("a b", "1", "", "адрес"), ("a.com", "x", "", "порт"), ("https://a.com:443", "", "", "https://"), ("a.com", "1", "a:b", "логин"), ("a.com", "1", "", "Список")] {
            (proxy.draft.host, proxy.draft.port, proxy.draft.user) = (host, port, user)
            await proxy.save(connect: true)
            #expect(proxy.problem?.contains(word) == true && proxy.isEditing && proxy.proxies.isEmpty)
        }
        #expect(steps.all.isEmpty)
    }

    @Test func removingForgetsPassword() async throws {
        let store = MemoryStore([item])
        let (_, proxy) = await make(store: store)
        await proxy.turnOn()
        await proxy.remove(item.id)
        #expect(try store.load().isEmpty && proxy.current == nil && steps.all.suffix(2) == ["proxy-off", "стоп"])
    }

    /// Работающий прокси, который не выключился, из списка не пропадает.
    @Test func workingProxyIsNotRemoved() async {
        let (_, proxy) = await make()
        await proxy.turnOn()
        await bridge.refuse(.busy)
        await proxy.remove(item.id)
        #expect(proxy.proxies == [item] && proxy.notice != nil && !steps.all.contains("стоп"))
    }

    @Test func switchingBetweenProxies() async throws {
        let store = MemoryStore([item, other])
        let (_, proxy) = await make(store: store)
        #expect(proxy.current == item)
        await proxy.connect(item.id)
        await proxy.connect(item.id)
        #expect(steps.all == ["проверка", "посредник", "proxy-on"])
        // Настройка macOS одна для всех прокси: меняется только посредник.
        await proxy.connect(other.id)
        #expect(steps.all.suffix(3) == ["проверка", "стоп", "посредник"] && proxy.current == other && proxy.isWanted)
        #expect(proxy.subtitle == "HTTP, 192.0.2.20:8080" && proxy.notice == nil)
        // Чужая строка удаляется, не трогая работающую.
        await proxy.remove(item.id)
        #expect(proxy.proxies == [other] && proxy.isWanted && steps.all.count == 6)
        #expect(preferences.string(forKey: ProxyModel.selectedKey) == other.id.uuidString)
    }

    /// Новый прокси не ответил: прежний ни на миг не останавливался, а объяснение остаётся на экране.
    @Test func deadProxyDoesNotReplaceWorkingOne() async throws {
        let (model, proxy) = await make(store: MemoryStore([item, other]))
        await proxy.turnOn()
        box.check = .unreachable
        await proxy.connect(other.id)
        #expect(steps.all == ["проверка", "посредник", "proxy-on", "проверка"])
        #expect(proxy.current == item && proxy.isConnected && proxy.notice?.contains("Остался прежний прокси") == true)
        #expect(preferences.string(forKey: ProxyModel.selectedKey) == item.id.uuidString)
        clock.now += ProxyModel.retryDelay + 1
        await model.refresh(); await settle(proxy)
        #expect(proxy.isConnected && steps.all.count == 4 && proxy.notice?.contains("Остался прежний прокси") == true)
        // Но не навсегда: прежний прокси работает, и напоминать об этом вечно незачем.
        clock.now += ProxyModel.troubleTime
        await model.refresh(); await settle(proxy)
        #expect(proxy.isConnected && proxy.notice == nil)
    }

    /// Отключить не вышло, посредник ещё ходит к прежнему прокси, а запись тем временем изменили.
    @Test func editAfterFailedTurnOff() async {
        let (_, proxy) = await make()
        await proxy.turnOn()
        await bridge.refuse(.busy)
        await proxy.turnOff()
        #expect(!proxy.isConnected && proxy.subtitle.hasPrefix("Ещё не выключен"))
        proxy.edit(item.id)
        proxy.draft.host = "192.0.2.77"
        await proxy.save(connect: false)
        await bridge.refuse(nil)
        await proxy.turnOn()
        // Новый адрес на экране - значит, и посредник запущен с ним.
        #expect(proxy.isConnected && proxy.subtitle.contains("192.0.2.77") && steps.all.suffix(3) == ["проверка", "стоп", "посредник"])
        await proxy.turnOff()
        await proxy.turnOn()
        #expect(proxy.isConnected)
    }

    /// Проверка идёт до 20 секунд, и всё это время работает прежний прокси.
    private func checking(_ proxy: ProxyModel, _ action: @escaping @MainActor () async -> Void) async -> Task<Void, Never> {
        await box.gate.close()
        let task = Task { await action() }
        while proxy.work != .checking { await Task.yield() }
        return task
    }

    @Test func quitDuringCheckKeepsOldChoice() async {
        let (_, proxy) = await make(store: MemoryStore([item, other]))
        await proxy.turnOn()
        let id = other.id, task = await checking(proxy) { await proxy.connect(id) }
        #expect(proxy.current == other && !proxy.isConnected && preferences.string(forKey: ProxyModel.selectedKey) == item.id.uuidString)
        await proxy.quit()
        await box.gate.open(); await task.value; await settle(proxy)
        #expect(steps.all == ["проверка", "посредник", "proxy-on", "проверка", "proxy-off", "стоп"])
        #expect(preferences.string(forKey: ProxyModel.selectedKey) == item.id.uuidString && preferences.bool(forKey: ProxyModel.wantedKey))
    }

    @Test func quitDuringFirstCheckTurnsNothingOn() async {
        let (_, proxy) = await make()
        let task = await checking(proxy) { await proxy.turnOn() }
        #expect(!preferences.bool(forKey: ProxyModel.wantedKey))
        await proxy.quit()
        await box.gate.open(); await task.value; await settle(proxy)
        #expect(steps.all == ["проверка"] && !preferences.bool(forKey: ProxyModel.wantedKey))
    }

    /// Без VPN новый не запустится, а без прежнего у программ не осталось бы посредника.
    @Test func lostVPNDuringCheckKeepsOldRelay() async {
        let (model, proxy) = await make(store: MemoryStore([item, other]))
        await proxy.turnOn()
        let id = other.id, task = await checking(proxy) { await proxy.connect(id) }
        await bridge.set(text: tunnelText.replacingOccurrences(of: "tunnel (VPN через utun9)", with: "closed (жду Wi-Fi)"))
        await model.refresh()
        await box.gate.open(); await task.value; await settle(proxy)
        #expect(!steps.all.contains("стоп") && proxy.current == item && proxy.notice?.contains("Остался прежний прокси") == true)
        #expect(!proxy.isConnected && proxy.subtitle == "Включится вместе с VPN")
        await bridge.set(text: tunnelText)
        await model.refresh(); await settle(proxy)
        #expect(proxy.isConnected && !steps.all.contains("стоп"))
    }

    /// Первое включение: VPN пропал во время проверки. Попытка повторяется, когда он вернётся.
    @Test func lostVPNDuringFirstCheckIsRetried() async {
        let (model, proxy) = await make(), task = await checking(proxy) { await proxy.turnOn() }
        await bridge.set(text: tunnelText.replacingOccurrences(of: "tunnel (VPN через utun9)", with: "closed (жду Wi-Fi)"))
        await model.refresh()
        await box.gate.open(); await task.value; await settle(proxy)
        #expect(steps.all == ["проверка"] && proxy.isWanted && preferences.bool(forKey: ProxyModel.wantedKey))
        await bridge.set(text: tunnelText)
        await model.refresh(); await settle(proxy)
        #expect(proxy.isConnected)
    }

    /// Правка работающего прокси: негодные данные не сохраняются, без перемен связь не рвётся.
    @Test func editingWorkingProxy() async throws {
        let store = MemoryStore([item]), (_, proxy) = await make(store: store)
        await proxy.turnOn()
        proxy.edit(item.id)
        await proxy.save(connect: true)
        #expect(steps.all == ["проверка", "посредник", "proxy-on"] && proxy.isConnected && !proxy.isEditing)
        proxy.edit(item.id)
        proxy.draft.password = "wrong"
        box.check = .badLogin
        await proxy.save(connect: true)
        #expect(proxy.isEditing && proxy.problem?.contains("Работает прежнее подключение") == true && proxy.isConnected)
        #expect(try store.load() == [item] && !steps.all.contains("стоп"))
        box.check = nil
        await proxy.save(connect: true)
        #expect(proxy.current?.settings?.password == "wrong" && proxy.isConnected && steps.all.suffix(3) == ["проверка", "стоп", "посредник"])
    }

    /// Настройка осталась от прошлого раза, а прокси не принял пароль: она убирается сразу, а причина остаётся на экране.
    @Test func reasonOutlivesCleanup() async {
        box.check = .badLogin
        await bridge.refuse(.busy, times: 1)
        await bridge.set(proxy: "включён")
        let (_, proxy) = await make()
        await proxy.turnOn()
        #expect(steps.all.last == "proxy-off" && !proxy.isWanted && proxy.notice?.contains("логин или пароль") == true)
    }

    /// Убрать настройку сразу не вышло: пока это важнее, а потом снова видна прежняя причина.
    @Test func reasonOutlivesFailedCleanup() async {
        let (model, proxy) = await make(store: MemoryStore([item, other]))
        await proxy.turnOn()
        await bridge.set(proxy: "включён")
        box.isPortBusy = true
        await bridge.refuse(.busy, times: 1)
        await proxy.connect(other.id)
        #expect(!proxy.isWanted && proxy.notice?.contains("17895") == false)
        clock.now += ProxyModel.retryDelay + 1
        await model.refresh(); await settle(proxy)
        #expect(steps.all.last == "proxy-off" && proxy.notice?.contains("17895") == true)
    }

    /// Служба молчит: что прокси включён, больше никто не подтверждает.
    @Test func staleAnswerIsNotConnected() async {
        let (model, proxy) = await make(wanted: true)
        #expect(proxy.isConnected)
        await bridge.fallSilent()
        await model.refresh(); await settle(proxy)
        #expect(!proxy.isConnected && proxy.subtitle == "Состояние неизвестно, жду ответа службы")
    }

    @Test func editingKeepsPlaceInList() async {
        let (_, proxy) = await make(store: MemoryStore([item, other]))
        proxy.edit(other.id)
        #expect(proxy.draft.host == "192.0.2.20" && proxy.editedID == other.id)
        proxy.draft.port = "3128"
        await proxy.save(connect: false)
        #expect(proxy.proxies.map(\.address) == ["192.0.2.10:1080", "192.0.2.20:3128"] && proxy.current == item)
        #expect(steps.all.isEmpty && !proxy.isEditing)
    }

    /// Пароль не сохраняли: после запуска прокси ждёт его, а не включается молча без входа.
    @Test func forgottenPasswordIsAsked() async throws {
        let locked = try JSONDecoder().decode(SavedProxy.self, from: Data("""
            {"id":"\(UUID())","kind":"socks5","host":"192.0.2.10","port":1080,"user":"u","remembersPassword":false}
            """.utf8))
        let (_, proxy) = await make(wanted: true, store: MemoryStore([locked]))
        #expect(steps.all.isEmpty && !proxy.isWanted && proxy.notice?.contains("пароль") == true)
        for connect in [proxy.turnOn, { await proxy.connect(locked.id) }] {
            proxy.cancelEditing()
            await connect()
            #expect(proxy.isEditing && proxy.editedID == locked.id && !proxy.isWanted && proxy.problem != nil)
        }
        proxy.draft.password = "secret"
        await proxy.save(connect: true)
        #expect(proxy.current?.settings == settings && proxy.isWanted && proxy.proxies.count == 1)
    }

    @Test func proxyMovesOutOfKeychain() async throws {
        let store = MemoryStore(), old = OldStore(settings)
        let (_, proxy) = await make(wanted: true, store: store, old: old)
        // В этот раз пароль известен, поэтому прокси включается как прежде.
        #expect(proxy.current?.settings == settings && proxy.current?.remembersPassword == false && proxy.isWanted)
        #expect(steps.all == ["посредник", "proxy-on"] && old.isEmpty && !preferences.bool(forKey: ProxyModel.oldKey))
        #expect(try store.load() == proxy.proxies)
    }

    @Test func refusedKeychainIsExplained() async {
        let (_, proxy) = await make(saved: false, old: OldStore())
        #expect(proxy.notice?.contains("Связке ключей") == true && preferences.bool(forKey: ProxyModel.oldKey))
        proxy.edit()
        (proxy.draft.host, proxy.draft.port) = ("192.0.2.1", "80")
        await proxy.save(connect: false)
        #expect(!preferences.bool(forKey: ProxyModel.oldKey) && proxy.notice == nil)
    }
}
