import Foundation
import GuardCore
import Testing
@testable import BridgeCore

/// Настоящий клиент и настоящий сервер на временном сокете. Root не нужен, vpn-guard подставной.
@Suite final class BridgeServerTests {
    let directory: TemporaryDirectory
    let script = FakeScript()
    let path: String
    let server: BridgeServer
    var client: BridgeClient { BridgeClient(path: path, trustedUID: getuid(), timeout: 5) }

    init() throws {
        directory = try TemporaryDirectory()
        path = directory.file("run/bridge.sock")
        let handler = BridgeHandler(script: script, authorization: FakeAuthorization(), timing: .quick)
        server = BridgeServer(path: path, group: nil, handler: handler, allowPeer: { $0 == getuid() })
        try server.start()
    }
    deinit { server.stop() }

    private func raw(_ bytes: String) throws -> Data {
        let fd = try UnixSocket.open()
        defer { close(fd) }
        try UnixSocket.withAddress(path) { connect(fd, $0, $1) }
        let deadline = MonotonicClock.uptime() + 5
        try UnixSocket.write(Data(bytes.utf8), to: fd, deadline: deadline)
        shutdown(fd, SHUT_WR)
        return try UnixSocket.readToEnd(fd, limit: 1 << 20, deadline: deadline).data
    }

    @Test func everyCommandWorks() async throws {
        for command in GuardCommand.allCases {
            #expect(try await client.send(command, server: command.needsServer ? ServerName("NL-FREE-12") : nil, config: command.needsConfig ? config : nil,
                                          profileMode: command.needsProfiles ? .second("family") : nil).command == command)
        }
        #expect(script.calls == [.status, .test, .on, .status, .status, .off, .status, .use, .status, .status, .proxyOn, .status, .proxyOff, .status, .addServer, .removeServer, .profiles, .status, .status])
        #expect(script.state.withLock { $0.config } == config)
        let big = Data(repeating: 0xFF, count: BridgeProtocol.maxConfigBytes)
        #expect(try await client.send(.addServer, server: nil, config: big).exitCode == 0)
        #expect(script.state.withLock { $0.config } == big)
        await #expect(throws: GuardError.rejected(.badRequest)) { try await self.client.send(.addServer, server: nil, config: big + big) }
    }

    @Test func injectionNeverReachesScript() throws {
        for line in ["VPNALL/1 profiles all\n", "VPNALL/1 profiles \(String(repeating: "a", count: 64)) second home;id\n", "VPNALL/1 status; id\n", "VPNALL/1 on && id\n", "VPNALL/1 set-conf /tmp/x\n", "VPNALL/1 pause\n", "VPNALL/1 proxy-on 192.0.2.1\n", "VPNALL/1 proxyOn\n", "VPNALL/1 use\n", "VPNALL/1 use ../wg\n", "VPNALL/1 use NL-1;id\n", "VPNALL/1 use NL-1 --x\n", "VPNALL/1 add-server\n", "VPNALL/1 add-server /etc/passwd\n", "VPNALL/1 remove-server\n", "VPNALL/1 remove-server ../wg\n", "GET / HTTP/1.1\r\n\r\n", "", String(repeating: "x", count: 5000)] {
            // На длинный мусор сервер вправе закрыть соединение, не дочитав.
            guard let data = try? raw(line), !data.isEmpty else { continue }
            #expect(throws: GuardError.rejected(.badRequest)) { try BridgeResponse.decode(data, for: .status) }
        }
        #expect(script.calls.isEmpty)
    }

    @Test func scriptFailuresReachTheApp() async {
        script.setFailure(.guardMissing)
        await #expect(throws: GuardError.rejected(.guardMissing)) { try await self.client.send(.status) }
        script.setFailure(nil)
        script.setCode(1, for: .on)
        await #expect(throws: GuardError.commandFailed(.on, output: "вывод on")) { try await self.client.send(.on) }
    }

    @Test func clientRefusesForeignServer() async {
        await #expect(throws: GuardError.untrustedBridge) { try await BridgeClient(path: self.path, trustedUID: 0, timeout: 5).send(.off) }
        #expect(script.calls.isEmpty)
    }

    @Test func missingBridgeAndTimeout() async throws {
        await #expect(throws: GuardError.bridgeNotInstalled) { try await BridgeClient(path: self.directory.file("none")).send(.status) }
        let gate = DispatchSemaphore(value: 0)
        script.setGate(gate)
        await #expect(throws: GuardError.timedOut) {
            try await BridgeClient(path: self.path, trustedUID: getuid(), timeout: 0.2).send(.status)
        }
        gate.signal()
    }

    private func open(_ bytes: String = "") throws -> Int32 {
        let fd = try UnixSocket.open()
        try UnixSocket.withAddress(path) { connect(fd, $0, $1) }
        if !bytes.isEmpty { try UnixSocket.write(Data(bytes.utf8), to: fd, deadline: MonotonicClock.uptime() + 5) }
        return fd
    }

    /// R11: чтением нельзя вытеснить on.
    @Test func readsDoNotBlockTurningOn() async throws {
        let gate = DispatchSemaphore(value: 0)
        script.setGate(gate)
        var clients: [Int32] = []
        defer { clients.forEach { close($0) } }
        for _ in 0..<BridgeServer.maxReads { clients.append(try open("VPNALL/1 status\n")) }
        try await eventually { self.script.calls.count == BridgeServer.maxReads }
        script.setGate(nil)
        for command in [GuardCommand.status, .diagnostics, .journal] {
            await #expect(throws: GuardError.rejected(.busy)) { try await self.client.send(command) }
        }
        #expect(try await client.send(.on).exitCode == 0)
        #expect(try await client.send(.off).exitCode == 0)
        for _ in clients { gate.signal() }
        // Места освободились.
        try await eventually { (try? self.raw("VPNALL/1 journal\n")).map { String(decoding: $0, as: UTF8.self).contains("журнал") } == true }
    }

    /// Соединения без запроса: восьми мало, чтобы помешать, а лишнее получает «занято», а не обрыв.
    @Test func silentConnectionsGetBusyNotBrokenPipe() async throws {
        var clients: [Int32] = []
        defer { clients.forEach { close($0) } }
        for _ in 0..<8 { clients.append(try open()) }
        #expect(try await client.send(.on).exitCode == 0)
        let started = MonotonicClock.uptime()
        while clients.count < BridgeServer.maxConnections { clients.append(try open()) }
        for _ in 0..<20 { await #expect(throws: GuardError.rejected(.busy)) { try await self.client.send(.on) } }
        // Иначе места уже освободил бы срок запроса, и проверка ничего не доказала бы.
        try #require(MonotonicClock.uptime() - started < BridgeServer.requestDeadline)
        // Молчащие уходят сами, даже если клиент их не закрывает.
        try await Task.sleep(for: .seconds(BridgeServer.requestDeadline + 0.3))
        #expect(try await client.send(.on).exitCode == 0)
    }

    /// Мост ответил и закрыл соединение раньше, чем клиент отправил запрос.
    @Test(arguments: [true, false]) func answerBeforeRequestIsNotLost(answered: Bool) throws {
        let address = directory.file("early"), listener = try UnixSocket.open(), fd = try UnixSocket.open()
        defer { close(listener); close(fd) }
        try UnixSocket.withAddress(address) { bind(listener, $0, $1) }
        try #require(listen(listener, 1) == 0)
        try UnixSocket.withAddress(address) { connect(fd, $0, $1) }
        let peer = accept(listener, nil, nil), deadline = MonotonicClock.uptime() + 5
        try #require(peer >= 0)
        let busy = try JSONEncoder().encode(BridgeResponse(command: nil, failure: .busy))
        if answered { try UnixSocket.write(busy, to: peer, deadline: deadline) }
        close(peer)
        // Проверка root на том конце тоже должна пережить закрытие.
        #expect(UnixSocket.peerUID(fd) == getuid())
        let line = Data("VPNALL/1 on\n".utf8)
        if answered {
            #expect(try BridgeClient.converse(line, fd, deadline).data == busy)
        } else {
            #expect(throws: UnixSocket.Failure(code: EPIPE)) { try BridgeClient.converse(line, fd, deadline) }
        }
    }

    @Test func foreignUserGetsNothing() async throws {
        let other = directory.file("other/bridge.sock")
        let handler = BridgeHandler(script: script, authorization: FakeAuthorization(), timing: .quick)
        let closed = BridgeServer(path: other, group: nil, handler: handler, allowPeer: { _ in false })
        try closed.start()
        defer { closed.stop() }
        await #expect(throws: GuardError.self) { try await BridgeClient(path: other, trustedUID: getuid(), timeout: 5).send(.status) }
        #expect(script.calls.isEmpty)
    }

    @Test func socketIsPrivateAndStaleOneIsReplaced() throws {
        #expect(RootPath.facts(path)?.mode == 0o660)
        #expect(RootPath.facts(directory.file("run"))?.mode == 0o750)
        let handler = BridgeHandler(script: script, authorization: FakeAuthorization(), timing: .quick)
        let next = BridgeServer(path: path, group: nil, handler: handler, allowPeer: { _ in true })
        try next.start()
        next.stop()
        let file = try directory.write("важное", to: "run/file")
        #expect(throws: UnixSocket.Failure.self) { try BridgeServer(path: file, group: nil, handler: handler, allowPeer: { _ in true }).start() }
        #expect(try String(contentsOfFile: file, encoding: .utf8) == "важное")
    }

    @Test func directoryLinkIsRefused() throws {
        let link = directory.file("link")
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: directory.file("run"))
        let handler = BridgeHandler(script: script, authorization: FakeAuthorization(), timing: .quick)
        #expect(throws: UnixSocket.Failure.self) { try BridgeServer(path: link + "/x.sock", group: nil, handler: handler, allowPeer: { _ in true }).start() }
    }
}
