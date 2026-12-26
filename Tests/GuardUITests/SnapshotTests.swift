import AppKit
import GuardCore
import ProxyRelay
import SwiftUI
import Testing
@testable import GuardUI

private let snapshotDirectory = ProcessInfo.processInfo.environment["VPNALL_SNAPSHOT_DIR"]

/// Картинки экранов для глаз и README. Без VPNALL_SNAPSHOT_DIR пропускается:
///   VPNALL_SNAPSHOT_DIR=build swift test --filter SnapshotTests
/// С VPNALL_SNAPSHOT_LANG=en экраны английские.
/// Каждый экран снимается дважды: светлый и, с суффиксом -dark, тёмный.
@MainActor @Suite(.enabled(if: snapshotDirectory != nil)) struct SnapshotTests {
    static let servers = "Сервер VPN: NL-825\nМожно выбрать: CH-1172 HU-16 NZ-41 RO-101 UA-136 US-CA-229 US-WA-277\n"
    static let switching = "ВНИМАНИЕ: быстрое переключение включено, у family сети не будет\n"
    static let oneServer = tunnelText + "Сервер VPN: NL-825\n"
    static let longCountry = tunnelText + "Сервер VPN: GS-3\nМожно выбрать: UM-1 GS-9\n"
    static let silent = tunnelText.replacingOccurrences(of: "tunnel (VPN через utun9)", with: "closed (VPN не работает: сервер VPN ещё не ответил)") + servers
    static let trialEnding = tunnelText + servers + "Пробный режим до: 2026-01-01 10:00:00\n"

    static let journal = """
    == /var/log/vpn-guard.log
    2026-01-01 09:00:00 Запуск
    2026-01-01 09:00:06 Запрет pf проверен, сетевые службы включены
    2026-01-01 09:00:06 Режим: closed. запуск
    2026-01-01 09:00:11 Режим: tunnel. VPN через utun9
    == /var/log/vpn-guard-watchdog.log
    2026-01-01 09:00:00 Основная служба не отвечает или ещё не запущена: закрываю сеть
    2026-01-01 09:00:07 Основная служба работает
    """
    static let diagnostics = "ок    ключ закрыт\nок    профили mac / family\nок    конфиг WireGuard\nок    синтаксис правил: closed\nок    список сетевых служб читается\n"

    init() { Language.use(ProcessInfo.processInfo.environment["VPNALL_SNAPSHOT_LANG"].flatMap(Language.init) ?? .ru) }

    private func model(_ paths: Set<String> = [], live: any GuardService = FakeService()) -> GuardModel {
        GuardModel(service: live, installation: { InstallationProbe { paths.contains($0) } })
    }

    private func live(_ text: String, code: Int32 = 0) async -> (GuardModel, FakeService) {
        let service = FakeService()
        await service.reply(to: .status, .success(statusResponse(text, code: code)))
        let model = model([InstallationProbe.guardDirectory, BridgeProtocol.socketPath], live: service)
        await model.tick()
        return (model, service)
    }

    private func save(_ view: some View, _ name: String) throws {
        for dark in [false, true] {
            let host = NSHostingView(rootView: view.background(Color(nsColor: .windowBackgroundColor)).environment(\.controlActiveState, .key))
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize), styleMask: .borderless, backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let url = URL(filePath: try #require(snapshotDirectory)).appending(path: name + (dark ? "-dark" : "") + ".png")
            try #require(bitmap.representation(using: .png, properties: [:])).write(to: url)
        }
    }

    private func savePanel(_ model: GuardModel, _ name: String, proxy: ProxyModel? = nil, speed: SpeedModel? = nil) throws {
        let proxy = proxy ?? ProxyModel(model: model, store: MemoryStore(), old: OldStore(), preferences: .temporary())
        try save(ControlPanel(model: model, proxy: proxy, speed: speed ?? .still(model, proxy), openSettings: {}, quit: {}), name)
    }

    @Test func livePanels() async throws {
        let (tunnel, service) = await live(tunnelText + Self.servers + Self.switching)
        try savePanel(tunnel, "live-tunnel")
        tunnel.ask(.use, server: ServerName("US-CA-229"))
        try savePanel(tunnel, "live-confirm-use")
        await service.hold()
        let action = Task { await tunnel.perform(.use) }
        while await service.waiting < 1 { await Task.yield() }
        try savePanel(tunnel, "live-running-use")
        await service.reply(to: .status, .failure(.timedOut))
        await service.release()
        await action.value

        let (off, _) = await live(tunnelText + Self.servers)
        try savePanel(off, "live-vpn")
        let direct = openText.replacingOccurrences(of: "На экране: mac", with: "На экране: home")
        try savePanel(await live("Профиль с VPN: work\nВторой профиль: home\n" + direct + Self.servers).0, "live-direct")
        let warnings = (1...6).map { Self.switching.replacingOccurrences(of: "family", with: "user\($0)") }.joined()
        try savePanel(await live(tunnelText + Self.servers + warnings).0, "live-many-notes")
        let (long, _) = await live(Self.longCountry)
        try savePanel(long, "live-long-country")
        long.ask(.use, server: ServerName("UM-1"))
        try savePanel(long, "live-long-route")
        long.cancel()
        long.ask(.use, server: ServerName("GS-9"))
        try savePanel(long, "live-same-country")
        off.ask(.off)
        try savePanel(off, "live-confirm-off")
        await off.perform(.off)

        let (on, _) = await live(offText + Self.servers, code: 1)
        try savePanel(on, "live-off")
        on.ask(.on)
        try savePanel(on, "live-confirm-on")

        let waiting = tunnelText.replacingOccurrences(of: "tunnel (VPN через utun9)", with: "closed (жду Wi-Fi)")
        try savePanel(await live(waiting + Self.servers).0, "live-waiting")
        try savePanel(await live(Self.silent).0, "live-silent")
        try savePanel(await live(failedText + Self.servers + "Запасной барьер: выключены сетевые службы: Wi-Fi;Ethernet;\n", code: 1).0, "live-failed")
        try savePanel(await live(Self.oneServer).0, "live-one-server")
        try savePanel(await live(offText + Self.servers + "ПЛОХО: запрет ещё стоит, повтори off\n", code: 1).0, "live-off-unfinished")
        let half = "Профиль с VPN: work\nВторой профиль: не задан\nВариант профилей: all\nПЛОХО: настройка профилей не завершена, повтори profiles\n"
        try savePanel(await live(tunnelText + Self.servers + half, code: 1).0, "live-profiles-unfinished")
        try savePanel(await live(offText + Self.servers + half, code: 1).0, "live-off-profiles-unfinished")

        let (failed, broken) = await live(tunnelText + Self.servers)
        await broken.reply(to: .off, .failure(.rejected(.notAuthorized)))
        failed.ask(.off)
        await failed.perform(.off)
        try savePanel(failed, "live-action-error")

        for (text, name) in [(Self.trialEnding, "live-trial"), (trialOverText + Self.servers, "live-trial-over")] {
            let (trial, _) = await live(text)
            try savePanel(trial, name)
            trial.ask(.on)
            try savePanel(trial, name + "-confirm")
        }
        let empty = model()
        await empty.tick()
        try savePanel(empty, "live-not-installed")

        let bridgeless = model([InstallationProbe.guardDirectory])
        try savePanel(bridgeless, "live-checking")
        await bridgeless.tick()
        try savePanel(bridgeless, "live-no-bridge")
    }

    @Test func proxyPanels() async throws {
        func proxy(_ model: GuardModel, wanted: Bool, _ failure: ProxyFailure? = nil) throws -> ProxyModel {
            let preferences = UserDefaults.temporary()
            preferences.set(wanted, forKey: ProxyModel.wantedKey)
            return ProxyModel(model: model, store: MemoryStore([
                SavedProxy(try ProxySettings(kind: .socks5, host: "192.0.2.10", port: "1080", user: "user", password: "secret"), remembersPassword: true),
                SavedProxy(try ProxySettings(kind: .http, host: "proxy.example.com", port: "8080", user: "", password: ""), remembersPassword: false),
            ]), old: OldStore(),
                              preferences: preferences, check: { _ in failure }, makeRelay: { _, _ in FakeRelay() })
        }
        let (on, _) = await live(tunnelText + Self.servers + "Прокси: включён\n")
        let running = try proxy(on, wanted: true)
        await running.sync()
        try savePanel(on, "live-proxy-on", proxy: running)
        let (off, _) = await live(tunnelText + Self.servers + "Прокси: выключен\n")
        let refused = try proxy(off, wanted: false, .badLogin)
        try savePanel(off, "live-proxy-off", proxy: refused)
        await refused.turnOn()
        try savePanel(off, "live-proxy-refused", proxy: refused)
        for (model, proxy, name) in [(on, running, "list"), (off, refused, "form")] {
            model.tab = .proxy
            if name == "form" { proxy.edit(proxy.selectedID); proxy.draft.remembersPassword = false }
            try save(DetailView(model: model, proxy: proxy, servers: ServersModel(model: model), speed: .still(model)).frame(width: 720, height: 560), "proxy-\(name)")
        }
    }

    @Test func speed() async throws {
        for hasProxy in [true, false] {
            let (model, service) = await live(tunnelText + Self.servers + "Прокси: \(hasProxy ? "включён" : "выключен")\n")
            let preferences = UserDefaults.temporary(), relay = FakeRelay(), name = hasProxy ? "" : "-vpn-only"
            preferences.set(hasProxy, forKey: ProxyModel.wantedKey)
            let settings = try ProxySettings(kind: .socks5, host: "192.0.2.10", port: "1080", user: "user", password: "secret")
            let proxy = ProxyModel(model: model, store: MemoryStore([SavedProxy(settings, remembersPassword: true)]), old: OldStore(), preferences: preferences, check: { _ in nil }, makeRelay: { _, _ in relay })
            await proxy.sync()
            let clock = ManualClock(), gate = Gate()
            let speed = SpeedModel(model: model, proxy: proxy, read: { _ in let all = Traffic(down: UInt64(clock.now * 5_300_000), up: UInt64(clock.now * 160_000)); return InterfaceTraffic(tunnel: all, cards: all) }, clock: { clock.now }) { route, report in
                if await gate.isClosed { report(.down(214)); await gate.wait() }
                return route == .vpn ? SpeedNumbers(down: 412, up: 96.4, delay: 38) : SpeedNumbers(down: 48.3, up: 21, delay: 142)
            }
            model.isVisible = true
            model.tab = .speed
            let view = DetailView(model: model, proxy: proxy, servers: ServersModel(model: model), speed: speed).frame(width: 720, height: 520)
            try save(view, "speed-empty" + name)
            for _ in 0..<3 { clock.now += 1; relay.count.withLock { $0.down += 390_000; $0.up += 12_000 }; speed.tick() }
            await speed.start()
            try save(view, "speed-results" + name)
            try savePanel(model, "live-speed" + name, proxy: proxy, speed: speed)
            await gate.close()
            let running = Task { await speed.start() }
            while speed.progress?.step != .down(214) { await Task.yield() }
            try save(view, "speed-running" + name)
            speed.stop()
            await gate.open()
            await running.value
            await service.reply(to: .status, .success(statusResponse(offText, code: 1)))
            await model.refresh()
            speed.tick()
            try save(DetailView(model: model, proxy: proxy, servers: ServersModel(model: model), speed: speed).frame(width: 600, height: 420), "speed-off" + name)
        }
    }

    @Test func details() async throws {
        let (model, service) = await live(tunnelText + Self.servers)
        await service.reply(to: .journal, .success(BridgeResponse(command: .journal, output: Self.journal)))
        await service.reply(to: .diagnostics, .success(BridgeResponse(command: .diagnostics, exitCode: 0, output: Self.diagnostics)))
        for tab in DetailTab.service {
            model.tab = tab
            await model.loadDetails()
            try save(DetailView(model: model, proxy: ProxyModel(model: model, store: MemoryStore(), old: OldStore(), preferences: .temporary()), servers: ServersModel(model: model), speed: .still(model)).frame(width: 720, height: 520), "details-\(tab)")
        }
        model.tab = .diagnostics
        await service.reply(to: .diagnostics, .failure(.malformedResponse))
        await model.loadDetails()
        let proxy = ProxyModel(model: model, store: MemoryStore(), old: OldStore(), preferences: .temporary())
        try save(DetailView(model: model, proxy: proxy, servers: ServersModel(model: model), speed: .still(model)).frame(width: 600, height: 420), "details-error")
    }

    @Test func emptyLists() async throws {
        let (model, _) = await live(tunnelText)
        let proxy = ProxyModel(model: model, store: MemoryStore(), old: OldStore(), preferences: .temporary())
        let view = DetailView(model: model, proxy: proxy, servers: ServersModel(model: model), speed: .still(model)).frame(width: 600, height: 420)
        try save(view, "servers-empty")
        model.tab = .proxy
        try save(view, "proxy-empty")
        proxy.edit()
        proxy.draft.remembersPassword = true
        try save(DetailView(model: model, proxy: proxy, servers: ServersModel(model: model), speed: .still(model)).frame(width: 600, height: 560), "proxy-remember")
    }

    @Test func serversAndGeneral() async throws {
        let (model, _) = await live(tunnelText + Self.servers)
        let servers = ServersModel(model: model) { _ in "192.0.2.77" }
        let proxy = ProxyModel(model: model, store: MemoryStore(), old: OldStore(), preferences: .temporary())
        func save(_ name: String, height: CGFloat = 680) throws {
            try self.save(DetailView(model: model, proxy: proxy, servers: servers, speed: .still(model), version: "0.9.0",
                                     login: LoginItem(path: "/Applications/VPNALL.app", read: { .enabled }, write: { _ in })).frame(width: 720, height: height), name)
        }
        model.tab = .servers
        try save("servers-list")
        servers.askRemoval(try #require(ServerName("HU-16")))
        try save("servers-remove")
        model.ask(.use, server: ServerName("RO-101"))
        try save("servers-use")
        model.cancel()
        let folder = URL.temporaryDirectory.appending(path: "vpnall-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = [("proton.conf", wireGuard(label: "JP#5")), ("old.conf", wireGuard(label: "HU#16")), ("office.conf", wireGuard()), ("wg-DE.conf", wireGuard(endpoint: "vpn.example.com:51820")),
                     ("notes.conf", "привет")].map { (folder.appending(path: $0.0), $0.1) }
        for (url, text) in files { try text.write(to: url, atomically: true, encoding: .utf8) }
        await servers.open(files.map(\.0))
        try save("servers-import")
        let (pending, _) = await live(tunnelText + "Сервер VPN: XX-1\nНовый файл этого сервера ещё не действует: use XX-1\nМожно выбрать: NL-825\n")
        pending.ask(.use, server: ServerName("XX-1"))
        try self.save(DetailView(model: pending, proxy: proxy, servers: ServersModel(model: pending), speed: .still(pending)).frame(width: 720, height: 420), "servers-new-file")
        model.tab = .general
        try save("general", height: 420)
        model.tab = .help
        for topic in HelpTopic.allCases {
            model.helpTopic = topic
            try save("help-\(topic)", height: 760)
        }
    }

    @Test func profiles() async throws {
        let one = "Профиль с VPN: work\nВторой профиль: не задан\nВариант профилей: one\n"
        let both = one.replacingOccurrences(of: "не задан", with: "home").replacingOccurrences(of: ": one", with: ": second"), all = one.replacingOccurrences(of: ": one", with: ": all")
        let text = tunnelText.replacingOccurrences(of: "На экране: mac", with: "На экране: work")
        let switching = Self.switching.replacingOccurrences(of: "family", with: "home")
        let gone = "ВНИМАНИЕ: профиля home нет в macOS, обычного интернета у него не будет\n"
        let restart = "Быстрое переключение: выключено\nВНИМАНИЕ: перезагрузи Mac, чтобы выключить быстрое переключение во всех сеансах\n"
        let everyone = ["home", "work"]
        let cases: [(String, String, [String], ProfileDraft, ProfileMode?)] = [
            ("both", both + text, everyone, ProfileDraft(), nil), ("one", one + text, everyone, ProfileDraft(), nil), ("all", all + text, everyone, ProfileDraft(), nil),
            ("draft", one + text, everyone, ProfileDraft(.second), nil), ("draft-many", one + text, ["home", "kids", "work"], ProfileDraft(.second), nil),
            ("alone", one + text, ["work"], ProfileDraft(.second), nil),
            ("confirm-second", one + text, everyone, ProfileDraft(.second), .second("home")), ("confirm-all", both + text, everyone, ProfileDraft(.all), .all),
            ("confirm-one", both + text, everyone, ProfileDraft(.one), .one), ("switching", both + text + switching, everyone, ProfileDraft(), nil),
            ("restart", both + text + restart, everyone, ProfileDraft(), nil), ("gone", both + text + gone, ["work"], ProfileDraft(), nil),
            ("off", both + offText, everyone, ProfileDraft(), nil), ("old", text, everyone, ProfileDraft(), nil),
            ("broken", all + failedText, everyone, ProfileDraft(), nil),
            ("blocked", all + text.replacingOccurrences(of: "tunnel (VPN через utun9)", with: "closed (VPN не работает: сервер VPN ещё не ответил)"), everyone, ProfileDraft(), nil),
            ("off-unfinished", all + offText + "ПЛОХО: настройка профилей не завершена, повтори profiles\n", everyone, ProfileDraft(), nil),
            ("unfinished", all + text + "ПЛОХО: настройка профилей не завершена, повтори profiles\n", everyone, ProfileDraft(), nil),
        ]
        for (name, text, users, draft, question) in cases {
            let (model, service) = await live(text, code: name.hasPrefix("off") || name == "unfinished" || name == "broken" ? 1 : 0)
            model.tab = .profiles
            if let question { model.ask(profiles: question); #expect(model.ui.confirming == .profiles) }
            // Окно создаёт черновик само, поэтому здесь та же вкладка внутри таких же полей.
            let view = VStack(alignment: .leading, spacing: 12) {
                Text(DetailTab.profiles.explanation).foregroundStyle(.secondary)
                ProfilesView(model: model, users: users, draft: draft)
            }
            .padding(.horizontal, 20).padding(.vertical, 14).background(.primary.opacity(0.03))
            try save(view.frame(width: 720, height: name.hasPrefix("both") || name == "switching" || name == "restart" ? 700 : 600), "profiles-\(name)")
            if name == "both" {
                let proxy = ProxyModel(model: model, store: MemoryStore(), old: OldStore(), preferences: .temporary())
                try save(DetailView(model: model, proxy: proxy, servers: ServersModel(model: model), speed: .still(model), users: { users }).frame(width: 720, height: 640), "profiles-window")
            }
            guard name == "confirm-all" else { continue }
            await service.hold()
            let action = Task { await model.perform(.profiles) }
            while await service.waiting < 1 { await Task.yield() }
            try save(view.frame(width: 720, height: 300), "profiles-running")
            try savePanel(model, "live-running-profiles")
            await service.release()
            await action.value
        }
    }

    /// Обычный опрос и смена страны не должны менять размер панели.
    @Test func panelSize() async throws {
        let (model, service) = await live(tunnelText + Self.servers)
        func size(_ guardModel: GuardModel) -> NSSize {
            let proxy = ProxyModel(model: guardModel, store: MemoryStore(), old: OldStore(), preferences: .temporary())
            return NSHostingView(rootView: ControlPanel(model: guardModel, proxy: proxy, speed: .still(guardModel), openSettings: {}, quit: {})).fittingSize
        }
        let normal = size(model)
        #expect(size(self.model([InstallationProbe.guardDirectory, BridgeProtocol.socketPath])) == normal)
        for text in [Self.oneServer, Self.longCountry, Self.silent, Self.trialEnding, tunnelText + Self.servers + Self.switching] {
            let (other, _) = await live(text)
            #expect(size(other) == normal)
        }
        model.ask(.off)
        #expect(size(model) == normal)
        model.cancel()
        model.ask(.use, server: ServerName("US-CA-229"))
        #expect(size(model) == normal)
        await service.hold()
        let action = Task { await model.perform(.use) }
        while await service.waiting < 1 { await Task.yield() }
        #expect(size(model) == normal)
        await service.release()
        await action.value
        #expect(size(model) == normal)
    }

    /// Return должен подтверждать включение, но никогда не должен выключать защиту.
    @Test func confirmationKeys() throws {
        func pressesReturn(_ command: GuardCommand, _ mode: ProfileMode? = nil) throws -> Bool {
            var ui = GuardUIState(installation: .ready, now: 0)
            ui.refreshed(statusResponse(tunnelText + "Профиль с VPN: mac\nВторой профиль: a\nВариант профилей: second\n"), at: 0)
            ui.ask(command, profiles: mode)
            var confirmed = false
            let host = NSHostingView(rootView: ConfirmationView(ui: ui, command: command, cancel: {}, perform: { confirmed = true }))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 180), styleMask: .borderless, backing: .buffered, defer: false)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                      windowNumber: window.windowNumber, context: nil, characters: "\r",
                                                      charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
            _ = host.performKeyEquivalent(with: event)
            return confirmed
        }
        #expect(try pressesReturn(.on))
        #expect(try !pressesReturn(.off))
        // И не должен открывать прямой интернет другому профилю.
        #expect(try !pressesReturn(.profiles, .second("b")))
        #expect(try pressesReturn(.profiles, .all))
    }

    /// Открытая панель после смены языка такая же, как заново созданная: ни одной карточки на старом языке.
    @Test func languageSwitch() async throws {
        let (model, _) = await live(tunnelText + Self.servers + Self.switching)
        let proxy = ProxyModel(model: model, store: MemoryStore(), old: OldStore(), preferences: .temporary())
        // Дальше без await: язык общий, а другие снимки в это время ждут.
        let old = Language.current
        defer { Language.use(old) }
        func host() -> NSHostingView<ControlPanel> { NSHostingView(rootView: ControlPanel(model: model, proxy: proxy, speed: .still(model), openSettings: {}, quit: {})) }
        func picture(_ host: NSHostingView<ControlPanel>) throws -> Data {
            RunLoop.main.run(until: .now + 0.1)
            host.frame.size = host.fittingSize
            host.layoutSubtreeIfNeeded()
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            return try #require(bitmap.representation(using: .png, properties: [:]))
        }
        model.select(.ru)
        let open = host(), russian = try picture(open)
        model.select(.en)
        let english = try picture(open)
        #expect(english != russian)
        #expect(try english == picture(host()))
        model.select(.ru)
        #expect(try picture(open) == russian)
    }
}
