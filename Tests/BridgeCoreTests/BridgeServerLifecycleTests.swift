import Foundation
import GuardCore
import Testing
@testable import BridgeCore

/// Запуск и остановка сервера. Здесь важно, что остановленный сервер не вмешивается в работу других.
@Suite struct BridgeServerLifecycleTests {
    let directory: TemporaryDirectory
    init() throws { directory = try TemporaryDirectory() }

    private func makeServer(_ path: String, _ script: FakeScript = FakeScript()) -> BridgeServer {
        BridgeServer(path: path, group: nil, handler: BridgeHandler(script: script, authorization: FakeAuthorization(), timing: .quick),
                     allowPeer: { $0 == getuid() })
    }

    private func status(_ path: String) async throws -> Int32? {
        try await BridgeClient(path: path, trustedUID: getuid(), timeout: 5).send(.status).exitCode
    }

    /// Раньше stop закрывал сокет, пока поток приёма ещё пользовался его номером. Номер доставался следующему
    /// серверу, и на его запросы отвечал остановленный.
    @Test func stoppedServerNeverAnswersForNextOne() async throws {
        let oldScript = FakeScript(), newScript = FakeScript()
        newScript.setCode(3, for: .status)
        var running: [(server: BridgeServer, path: String)] = []
        defer { running.forEach { $0.server.stop() } }
        for index in 0..<20 {
            let old = makeServer(directory.file("run/old\(index)"), oldScript)
            try old.start()
            usleep(2_000) // Поток приёма успевает уйти в ожидание.
            old.stop()
            let path = directory.file("run/new\(index)")
            let next = makeServer(path, newScript)
            try next.start()
            running.append((next, path))
        }
        // Старый поток возвращался к номеру сокета через 50 мс.
        try await Task.sleep(for: .milliseconds(120))
        for _ in 0..<4 {
            for item in running { #expect(try await status(item.path) == 3) }
        }
        #expect(oldScript.calls.isEmpty)
        #expect(newScript.calls.count == 80)
    }

    @Test func stopIsRepeatableAndServerCanStartAgain() async throws {
        let path = directory.file("run/a"), server = makeServer(path)
        server.stop()
        for _ in 0..<3 {
            try server.start()
            #expect(try await status(path) == 0)
            #expect(throws: UnixSocket.Failure(code: EALREADY)) { try server.start() }
            #expect(try await status(path) == 0)
            DispatchQueue.concurrentPerform(iterations: 4) { _ in server.stop() }
            #expect(RootPath.facts(path) == nil)
            await #expect(throws: GuardError.bridgeNotInstalled) { try await status(path) }
        }
    }

    /// Адрес уже занял другой сервер: остановка прежнего не должна удалить чужой сокет.
    @Test func stopKeepsSocketOfAnotherServer() async throws {
        let path = directory.file("run/a"), script = FakeScript()
        script.setCode(3, for: .status)
        let first = makeServer(path), second = makeServer(path, script)
        try first.start()
        try second.start()
        defer { second.stop() }
        first.stop()
        #expect(try await status(path) == 3)
    }

    /// Начатый запрос получает ответ, а stop его не ждёт: off может идти минуты.
    @Test func stopDoesNotBreakRunningRequest() async throws {
        let path = directory.file("run/a"), script = FakeScript(), gate = DispatchSemaphore(value: 0)
        script.setGate(gate)
        let server = makeServer(path, script)
        try server.start()
        async let answer = status(path)
        while script.calls.isEmpty { try await Task.sleep(for: .milliseconds(1)) }
        server.stop()
        gate.signal()
        #expect(try await answer == 0)
    }
}
