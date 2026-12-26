import Foundation
import GuardCore
import Testing
@testable import GuardUI

/// Файл с ненастоящими ключами.
func wireGuard(label: String? = nil, endpoint: String = "192.0.2.10:51820", extra: String = "") -> String {
    let key = Data(repeating: 1, count: 32).base64EncodedString()
    return "[Interface]\n# Key for test\nPrivateKey = \(key)\nAddress = 10.2.0.2/32\nDNS = 10.2.0.1\n\(extra)\n[Peer]\n\(label.map { "# \($0)\n" } ?? "")PublicKey = \(key)\nAllowedIPs = 0.0.0.0/0, ::/0\nEndpoint = \(endpoint)\n"
}

@MainActor @Suite final class ServersModelTests {
    let service = FakeService()
    let folder = URL.temporaryDirectory.appending(path: "vpnall-\(UUID().uuidString)")
    init() throws { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    deinit { try? FileManager.default.removeItem(at: folder) }

    private func make(_ address: String? = nil) async -> (GuardModel, ServersModel) {
        await service.reply(to: .status, .success(statusResponse(tunnelText + "Сервер VPN: NL-825\nМожно выбрать: DE-1 HU-16\n")))
        let model = GuardModel(service: service, installation: { InstallationProbe { [InstallationProbe.guardDirectory, BridgeProtocol.socketPath].contains($0) } })
        await model.tick()
        return (model, ServersModel(model: model) { _ in address })
    }

    private func file(_ name: String, _ text: String) throws -> URL {
        let url = folder.appending(path: name)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    @Test func namedFileIsAdded() async throws {
        let (_, servers) = await make()
        await servers.open([try file("a.conf", wireGuard(label: "JP#5")), try file("b.conf", wireGuard(label: "HU#16"))])
        #expect(servers.names.map { $0?.text } == ["JP-5", "HU-16"] && servers.canAdd)
        let old = try #require(ServerName("HU-16")), new = try #require(ServerName("JP-5"))
        #expect(servers.replaces(old) && !servers.replaces(new))
        await servers.add()
        #expect(servers.items.isEmpty && servers.error == nil && servers.work == nil && servers.message?.contains("Япония") == true)
        let sent = try #require(await service.configs.first)
        #expect(sent.components(separatedBy: "[Interface]").count == 3 && sent.contains("# JP#5\n") && !sent.contains("Key for test"))
        #expect(await service.sent.suffix(2) == [.addServer, .status])
    }

    /// Без имени страну указывает владелец, а номер не совпадает ни с одним известным.
    @Test func namelessFileNeedsCountry() async throws {
        let (_, servers) = await make()
        await servers.open([try file("my-vpn.conf", wireGuard()), try file("wg-DE.conf", wireGuard())])
        #expect(servers.items.map(\.country) == ["", "DE"] && servers.names.map { $0?.text } == [nil, "DE-2"] && !servers.canAdd)
        servers.setCountry("DE", for: servers.items[0].id)
        #expect(servers.names.map { $0?.text } == ["DE-2", "DE-3"] && servers.canAdd)
        await servers.add()
        #expect(await service.configs.first?.contains("# DE#2\n") == true)
        #expect(await service.configs.first?.contains("# DE#3\n") == true)
    }

    @Test func badFilesBlockAdding() async throws {
        let (_, servers) = await make()
        await servers.open([try file("a.conf", wireGuard(label: "JP#5")), try file("b.conf", "привет"), try file("c.conf", wireGuard(extra: "PostUp = id")),
                            folder.appending(path: "none.conf"), try file("d.conf", wireGuard(label: "FR#1", endpoint: "vpn.example.com:1"))])
        #expect(servers.items.map(\.problem) == [nil, .notWireGuard, .commands, .unreadable, .unknownHost("vpn.example.com")] && !servers.canAdd)
        await servers.add()
        #expect(await service.configs.isEmpty)
        for item in servers.items where item.problem != nil { servers.discard(item.id) }
        #expect(servers.canAdd)
        servers.cancel()
        #expect(servers.items.isEmpty)
    }

    @Test func hostNameBecomesAddress() async throws {
        let (_, servers) = await make("192.0.2.77")
        await servers.open([try file("a.conf", wireGuard(label: "JP#5", endpoint: "vpn.example.com:443"))])
        await servers.add()
        #expect(await service.configs.first?.contains("Endpoint = 192.0.2.77:443\n") == true)
    }

    @Test func sameServerTwiceKeepsLast() async throws {
        let (_, servers) = await make()
        await servers.open([try file("a.conf", wireGuard(label: "JP#5")), try file("b.conf", wireGuard(label: "JP#5"))])
        #expect(servers.items.map(\.fileName) == ["b.conf"])
    }

    /// Отказ оставляет файлы на месте: пароль можно ввести ещё раз.
    @Test func refusalKeepsFiles() async throws {
        let (_, servers) = await make()
        await service.reply(to: .addServer, .failure(.rejected(.notAuthorized)))
        await servers.open([try file("a.conf", wireGuard(label: "JP#5"))])
        await servers.add()
        #expect(servers.error == .rejected(.notAuthorized) && servers.items.count == 1 && servers.canAdd && servers.message == nil)
    }

    @Test func removal() async throws {
        let (_, servers) = await make()
        servers.askRemoval(try #require(ServerName("NL-825")))
        #expect(servers.removing == nil)
        await servers.remove()
        #expect(await !service.sent.contains(.removeServer))
        servers.askRemoval(try #require(ServerName("HU-16")))
        await servers.remove()
        #expect(servers.removing == nil && servers.error == nil)
        #expect(await service.sent.suffix(2) == [.removeServer, .status])
        #expect(await service.servers.contains(ServerName("HU-16")))
    }

    /// Пока список неизвестен, свободный номер не подобрать, а если он изменился, прежний сервер молча не заменяется.
    @Test func staleListIsNotTrusted() async throws {
        let (_, servers) = await make()
        await servers.open([try file("wg-DE.conf", wireGuard())])
        #expect(servers.names.first??.text == "DE-2")
        await service.reply(to: .status, .success(statusResponse(tunnelText + "Сервер VPN: NL-825\nМожно выбрать: DE-1 DE-2 HU-16\n")))
        await servers.add()
        #expect(await service.configs.isEmpty)
        #expect(servers.items.count == 1 && servers.names.first??.text == "DE-3" && servers.message?.contains("изменился") == true && servers.error == nil)
        await servers.add()
        #expect(await service.configs.first?.contains("# DE#3\n") == true)
        let model = GuardModel(service: service, installation: { InstallationProbe { _ in true } }), early = ServersModel(model: model) { _ in nil }
        await early.open([try file("a.conf", wireGuard(label: "JP#5"))])
        #expect(!early.canAdd)
        await model.tick()
        #expect(early.canAdd)
    }

    /// Папка или канал вместо файла не вешают приложение, а долгую проверку можно бросить.
    @Test func strangeFilesAndCancel() async throws {
        let (model, servers) = await make()
        let pipe = folder.appending(path: "pipe.conf")
        #expect(mkfifo(pipe.path, 0o600) == 0)
        await servers.open([pipe, folder])
        #expect(servers.items.map(\.problem) == [.unreadable, .unreadable])
        let gate = FakeService()
        await gate.hold()
        let slow = ServersModel(model: model) { _ in _ = try? await gate.send(.status); return "192.0.2.77" }
        let url = try file("a.conf", wireGuard(label: "JP#5", endpoint: "vpn.example.com:443"))
        let opening = Task { await slow.open([url]) }
        while await gate.waiting < 1 { await Task.yield() }
        #expect(slow.work == .checking)
        slow.cancel()
        #expect(slow.work == nil)
        await gate.release()
        await opening.value
        #expect(slow.items.isEmpty && slow.work == nil)
    }

    /// Пока окно пароля ждёт, смену страны начать нельзя, и экран не застревает в «Меняю страну…».
    @Test func onlyOneChangeAtATime() async throws {
        let (model, servers) = await make()
        await servers.open([try file("a.conf", wireGuard(label: "JP#5"))])
        model.ask(.use, server: ServerName("HU-16"))
        await service.hold()
        let adding = Task { await servers.add() }
        while await service.waiting < 1 { await Task.yield() }
        await model.perform(.use)
        #expect(model.ui.running == nil && model.ui.actionError == .rejected(.busy))
        await service.release()
        await adding.value
        #expect(await !service.sent.contains(.use))
        model.ask(.use, server: ServerName("HU-16"))
        await model.perform(.use)
        #expect(await service.sent.contains(.use))
        #expect(model.ui.running == nil && model.ui.actionError == nil)
    }

    /// Новый файл нынешнего сервера включается той же командой, даже если сервер один.
    @Test func newFileOfCurrentServerIsApplied() async throws {
        let one = tunnelText + "Сервер VPN: NL-825\n"
        await service.reply(to: .status, .success(statusResponse(one + "Новый файл этого сервера ещё не действует: use NL-825\n")))
        let model = GuardModel(service: service, installation: { InstallationProbe { _ in true } }), current = ServerName("NL-825")
        await model.tick()
        #expect(model.ui.canApplyNewFile)
        model.ask(.use, server: current)
        await service.reply(to: .status, .success(statusResponse(one)))
        await model.perform(.use)
        #expect(await service.sent == [.status, .use, .status])
        #expect(await service.servers[1] == current)
        model.ask(.use, server: current)
        #expect(!model.ui.canApplyNewFile && model.ui.confirming == nil)
    }

    @Test func countriesHaveNames() {
        #expect(ServersModel.countries.count > 200 && ServersModel.countries.contains { $0.code == "NL" && $0.title.contains("Нидерланды") })
    }

    /// Возврат на вкладку «Служба» открывает тот же раздел.
    @Test func serviceTabIsRemembered() async {
        let (model, _) = await make()
        #expect(model.tab == .servers && model.serviceTab == .status)
        model.tab = .journal
        model.tab = .general
        #expect(model.serviceTab == .journal)
    }
}
