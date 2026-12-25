import AppKit
import GuardCore
import ProxyRelay
import SwiftUI
import Testing
@testable import GuardUI

private let snapshotDirectory = ProcessInfo.processInfo.environment["VPNALL_SNAPSHOT_DIR"]

/// Картинки экранов для глаз и README. Без VPNALL_SNAPSHOT_DIR пропускается:
///   VPNALL_SNAPSHOT_DIR=build swift test --filter SnapshotTests
/// Каждый экран снимается дважды: светлый и, с суффиксом -dark, тёмный.
@MainActor @Suite(.enabled(if: snapshotDirectory != nil)) struct SnapshotTests {
    static let servers = "Сервер VPN: NL-825\nМожно выбрать: CH-1172 HU-16 NZ-41 RO-101 UA-136 US-CA-229 US-WA-277\n"
    static let switching = "ВНИМАНИЕ: быстрое переключение включено, у family сети не будет\n"

    private func model(_ paths: Set<String> = [], live: any GuardService = FakeService()) -> GuardModel {
        GuardModel(live: live, demo: DemoGuardService(delay: .zero), installation: { InstallationProbe { paths.contains($0) } })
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

    private func savePanel(_ model: GuardModel, _ name: String, proxy: ProxyModel? = nil) throws {
        try save(ControlPanel(model: model, proxy: proxy ?? ProxyModel(model: model, store: MemoryStore(), preferences: .temporary()), openDetails: {}, quit: {}), name)
    }

    @Test func demo() async throws {
        for scenario in DemoGuardService.Scenario.allCases {
            let model = model()
            await model.select(scenario)
            try savePanel(model, "demo-\(scenario.rawValue)")
        }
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
        off.ask(.off)
        try savePanel(off, "live-confirm-off")
        await off.perform(.off)

        let (on, _) = await live(offText + Self.servers, code: 1)
        try savePanel(on, "live-off")
        on.ask(.on)
        try savePanel(on, "live-confirm-on")

        let waiting = tunnelText.replacingOccurrences(of: "tunnel (VPN через utun9)", with: "closed (жду Wi-Fi)")
        try savePanel(await live(waiting + Self.servers).0, "live-waiting")
        let silent = tunnelText.replacingOccurrences(of: "tunnel (VPN через utun9)", with: "closed (VPN не работает: сервер VPN ещё не ответил)")
        try savePanel(await live(silent + Self.servers).0, "live-silent")
        try savePanel(await live(failedText + Self.servers + "Запасной барьер: выключены сетевые службы: Wi-Fi;Ethernet;\n", code: 1).0, "live-failed")
        try savePanel(await live(tunnelText + "Сервер VPN: NL-825\n").0, "live-one-server")

        let (failed, broken) = await live(tunnelText + Self.servers)
        await broken.reply(to: .off, .failure(.rejected(.notAuthorized)))
        failed.ask(.off)
        await failed.perform(.off)
        try savePanel(failed, "live-action-error")

        let bridgeless = model([InstallationProbe.guardDirectory])
        try savePanel(bridgeless, "live-checking")
        await bridgeless.tick()
        try savePanel(bridgeless, "live-no-bridge")
    }

    @Test func proxyPanels() async throws {
        func proxy(_ model: GuardModel, wanted: Bool, _ failure: ProxyFailure? = nil) throws -> ProxyModel {
            let preferences = UserDefaults.temporary()
            preferences.set(true, forKey: ProxyModel.savedKey)
            preferences.set(wanted, forKey: ProxyModel.wantedKey)
            return ProxyModel(model: model, store: MemoryStore(try ProxySettings(kind: .socks5, host: "192.0.2.10", port: "1080", user: "user", password: "secret")),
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
        refused.edit()
        try savePanel(off, "live-proxy-form", proxy: refused)
    }

    @Test func details() async throws {
        let model = model()
        await model.tick()
        for tab in DetailTab.allCases {
            model.tab = tab
            await model.loadDetails()
            try save(DetailView(model: model).frame(width: 720, height: 460), "details-\(tab)")
        }
    }
}
