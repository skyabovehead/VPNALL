import Foundation
import GuardCore
import ProxyRelay
import Testing
import os
@testable import GuardUI

final class ManualClock: @unchecked Sendable { var now: TimeInterval = 100 }

/// Замер стоит, пока ворота закрыты.
actor Gate {
    private(set) var isClosed = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    func close() { isClosed = true }
    func open() { isClosed = false; for one in waiting { one.resume() }; waiting = [] }
    func wait() async { if isClosed { await withCheckedContinuation { waiting.append($0) } } }
}

extension SpeedModel {
    /// Для экранов, где скорость ни при чём: ни счётчиков, ни сети.
    static func still(_ model: GuardModel, _ proxy: ProxyModel? = nil) -> SpeedModel {
        SpeedModel(model: model, proxy: proxy ?? ProxyModel(model: model, store: MemoryStore(), old: OldStore(), preferences: .temporary()), read: { _ in nil }, clock: { 0 }, measure: { _, _ in throw SpeedFailure() })
    }
}

@Suite struct SpeedMathTests {
    @Test func meter() {
        var meter = SpeedMeter()
        func add(_ down: UInt64, _ up: UInt64, _ time: Double, _ source: String = "utun9") -> SpeedRate? { meter.add(Traffic(down: down, up: up), from: source, at: time) }
        #expect(add(1000, 0, 1) == nil)
        #expect(add(1_001_000, 125_000, 2) == SpeedRate(down: 8, up: 1))
        // Среднее за две последние секунды, старая отметка забыта.
        #expect(add(1_001_000, 125_000, 3) == SpeedRate(down: 4, up: 0.5))
        #expect(add(1_001_000, 125_000, 4) == SpeedRate(down: 0, up: 0))
        // Новый туннель, сброшенный счётчик и сон Mac не дают ложного скачка.
        #expect(add(9_000_000, 125_000, 5, "utun4") == nil)
        #expect(add(10, 125_000, 6, "utun4") == nil)
        #expect(add(9_000_000, 125_000, 60, "utun4") == nil)
        #expect(meter.add(nil, from: "utun4", at: 61) == nil && add(9_000_000, 125_000, 62, "utun4") == nil)
    }

    @Test func window() {
        var window = SpeedWindow()
        #expect(window.speed == 0 && window.begun == nil)
        for i in 0...10 { window.add(0, at: Double(i) / 10) }
        // Ожидание ответа в скорость не входит.
        #expect(window.begun == nil)
        // Первую секунду 1 Мбайт/с, потом ровно 10.
        for i in 1...10 { window.add(i * 100_000, at: 1 + Double(i) / 10) }
        #expect(window.begun == 1 && abs(window.speed - 8) < 0.01)
        for i in 1...30 { window.add(1_000_000 + i * 1_000_000, at: 2 + Double(i) / 10) }
        #expect(abs(window.speed - 80) < 0.01)
        // Предел данных кончился за полсекунды: первая треть ушла на разгон.
        window = SpeedWindow()
        window.add(0, at: 0)
        for (time, bytes) in [(0.1, 1_000_000), (0.2, 4_000_000), (0.3, 8_000_000), (0.4, 12_000_000)] { window.add(bytes, at: time) }
        #expect(abs(window.speed - 320) < 0.01)
        // Ответы приходят рывками: важен наклон по всем отметкам, а не две крайние (они дали бы 10,67).
        window = SpeedWindow()
        window.add(0, at: 0)
        for (time, bytes) in [(1.0, 1_000_000), (2, 2_000_000), (3, 2_000_000), (4, 5_000_000)] { window.add(bytes, at: time) }
        #expect(abs(window.speed - 9.6) < 0.01)
        // Всё уложилось в один опрос.
        window = SpeedWindow()
        window.add(0, at: 0); window.add(1_000_000, at: 0.05)
        #expect(abs(window.speed - 160) < 0.01 && !window.isEnough)
    }

    @Test func text() {
        for (value, ru, en) in [(0.0, "0", "0"), (0.04, "0", "0"), (0.05, "0,1", "0.1"), (9.94, "9,9", "9.9"), (9.96, "10", "10"), (412.4, "412", "412")] {
            #expect(Language.$local.withValue(.ru) { SpeedRate.text(value) } == ru && Language.$local.withValue(.en) { SpeedRate.text(value) } == en)
        }
    }

    /// Настоящие счётчики этого Mac: у петли они есть и не убывают.
    @Test func interfaceCounters() throws {
        let first = try #require(InterfaceTraffic.read("lo0")), second = try #require(InterfaceTraffic.read("lo0"))
        #expect(second.tunnel.down >= first.tunnel.down && second.cards.down >= first.cards.down)
        #expect(InterfaceTraffic.read("нет такого") == nil && InterfaceTraffic.read("") == nil)
    }
}

@MainActor @Suite struct SpeedModelTests {
    let clock = ManualClock(), steps = Steps(), relay = FakeRelay()
    let bridge: ProxyBridge
    init() { bridge = ProxyBridge(steps) }

    private func make(wanted: Bool, _ measure: @escaping SpeedModel.Measure) async throws -> (GuardModel, ProxyModel, SpeedModel) {
        let model = GuardModel(service: bridge, installation: { InstallationProbe { _ in true } })
        let preferences = UserDefaults.temporary(), relay = relay, clock = clock
        preferences.set(wanted, forKey: ProxyModel.wantedKey)
        let settings = try ProxySettings(kind: .http, host: "192.0.2.1", port: "8080", user: "", password: "")
        let proxy = ProxyModel(model: model, store: MemoryStore([SavedProxy(settings, remembersPassword: true)]), old: OldStore(), preferences: preferences, check: { _ in nil }, makeRelay: { _, _ in relay })
        await model.refresh()
        await proxy.sync()
        while proxy.work != nil { await Task.yield() }
        model.isVisible = true
        return (model, proxy, SpeedModel(model: model, proxy: proxy, read: {
            // Туннель считает входящее дважды, карта добавляет обёртку.
            guard $0 == "utun9" else { return nil }
            return InterfaceTraffic(tunnel: Traffic(down: UInt64(clock.now * 2_000_000), up: UInt64(clock.now * 500_000)),
                                    cards: Traffic(down: UInt64(clock.now * 1_050_000), up: UInt64(clock.now * 525_000)))
        }, clock: { clock.now }, measure: measure))
    }
    private nonisolated static let numbers = SpeedNumbers(down: 100, up: 10, delay: 20)
    private nonisolated static let server = "Сервер VPN: NL-1\n"

    @Test func liveSpeed() async throws {
        let (model, proxy, speed) = try await make(wanted: true) { _, _ in Self.numbers }
        #expect(proxy.isConnected)
        speed.tick()
        #expect(speed.vpn == nil && speed.proxied == nil)
        clock.now += 1; relay.count.withLock { $0 = Traffic(down: 125_000, up: 250_000) }
        speed.tick()
        #expect(speed.vpn == SpeedRate(down: 8.4, up: 4) && speed.proxied == SpeedRate(down: 1, up: 2))
        // Панель закрыта: считать незачем.
        model.isVisible = false; speed.tick()
        #expect(speed.vpn == nil && speed.proxied == nil)
        // Обычный интернет через VPN не идёт.
        model.isVisible = true
        await bridge.set(text: openText); await model.refresh()
        speed.tick(); clock.now += 1; speed.tick()
        #expect(speed.vpn == nil && !speed.canStart)
    }

    @Test func testsVPNThenProxy() async throws {
        await bridge.set(text: tunnelText + Self.server)
        let steps = Steps()
        let (_, _, speed) = try await make(wanted: true) { route, _ in steps.add("\(route)"); return Self.numbers }
        await speed.start()
        #expect(steps.all == ["vpn", "proxy"] && speed.progress == nil && speed.problem == nil)
        #expect(speed.results.map(\.address) == [nil, "192.0.2.1:8080"] && speed.results.map(\.server) == [ServerName("NL-1"), ServerName("NL-1")])
        // Повтор заменяет прежнее число, а не копит строки.
        await speed.start()
        #expect(speed.results.count == 2)
    }

    @Test func withoutProxyOnlyVPN() async throws {
        let steps = Steps()
        let (_, _, speed) = try await make(wanted: false) { route, _ in steps.add("\(route)"); return Self.numbers }
        await speed.start()
        #expect(steps.all == ["vpn"] && speed.results.count == 1)
    }

    /// Без подтверждённого VPN замер ушёл бы мимо него.
    @Test(arguments: [offText, openText, failedText])
    func neverWithoutVPN(text: String) async throws {
        let steps = Steps()
        await bridge.set(text: text)
        let (_, _, speed) = try await make(wanted: false) { route, _ in steps.add("\(route)"); return Self.numbers }
        await speed.start()
        #expect(!speed.canStart && steps.all.isEmpty && speed.results.isEmpty)
    }

    /// Страну сменили посреди замера: число ничьё, его не показываем.
    @Test func changeDuringTest() async throws {
        await bridge.set(text: tunnelText + Self.server)
        let bridge = bridge
        let (_, _, speed) = try await make(wanted: true) { _, _ in await bridge.set(text: tunnelText + "Сервер VPN: US-1\n"); return Self.numbers }
        await speed.start()
        #expect(speed.results.isEmpty && speed.problem != nil && speed.progress == nil)
    }

    /// Служба замолчала к концу замера: через VPN ли он шёл, никто не подтвердил.
    @Test func silentServiceProvesNothing() async throws {
        let bridge = bridge
        let (_, _, speed) = try await make(wanted: false) { _, _ in await bridge.fallSilent(); return Self.numbers }
        await speed.start()
        #expect(speed.results.isEmpty && speed.problem?.contains("не подтвердила") == true)
    }

    @Test(.timeLimit(.minutes(1))) func stopAndTick() async throws {
        let gate = Gate(); await gate.close()
        let (model, _, speed) = try await make(wanted: false) { _, report in report(.down(5)); await gate.wait(); try Task.checkCancellation(); return Self.numbers }
        var running = Task { await speed.start() }
        while speed.progress?.step != .down(5) { await Task.yield() }
        #expect(!speed.canStart)
        speed.tick()
        #expect(speed.progress != nil && speed.problem == nil)
        speed.stop(); await gate.open(); await running.value
        // Остановил человек: объяснять нечего.
        #expect(speed.progress == nil && speed.problem == nil && speed.results.isEmpty)

        await gate.close()
        running = Task { await speed.start() }
        while speed.progress?.step != .down(5) { await Task.yield() }
        await bridge.set(text: offText); await model.refresh()
        speed.tick(); await gate.open(); await running.value
        #expect(speed.progress == nil && speed.problem != nil && speed.results.isEmpty)
    }

    @Test func failures() async throws {
        let (_, _, speed) = try await make(wanted: true) { route, _ in if route == .proxy { throw SpeedFailure() }; return Self.numbers }
        await speed.start()
        #expect(speed.results.count == 1)
        for language in Language.allCases {
            let text = try #require(Language.$local.withValue(language) { speed.problem })
            #expect(text.contains(language == .ru ? "через прокси" : "proxy test") && text.contains(/[а-я]/) == (language == .ru))
        }
    }
}

/// Замер по-настоящему, но на своём сервере в этом же Mac.
@Suite(.serialized) struct SpeedProbeTests {
    private func probe(_ server: SpeedServer, relay: UInt16 = 9) -> SpeedProbe {
        var probe = SpeedProbe(base: URL(string: "http://127.0.0.1:\(server.port)/gm")!, relayPort: relay)
        probe.seconds = 1.6; probe.patience = 2
        return probe
    }

    @Test func measures() async throws {
        let server = try SpeedServer(), steps = Steps()
        let numbers = try await probe(server).measure(.vpn) { step in
            switch step { case .delay: steps.add("delay"); case .down: steps.add("down"); case .up: steps.add("up") }
        }
        #expect(numbers.down > 1 && numbers.up > 1 && numbers.delay > 0 && numbers.delay < 1000, "\(numbers)")
        #expect(steps.all.first == "delay" && steps.all.contains("down") && steps.all.last == "up")
        // Ни имени программы, ни языка владельца серверу не нужно.
        #expect(server.heads.allSatisfy { !$0.lowercased().contains("vpnall") && $0.contains("User-Agent: speedtest") && $0.contains("Accept-Language: *\r\n") })
    }

    /// Медленный прокси за настоящим посредником. Тот забирает мегабайты мгновенно, а считать нужно дошедшие.
    @Test(.timeLimit(.minutes(1)), arguments: [4.0, 24]) func slowProxyIsNotFlattered(megabits: Double) async throws {
        let server = try SpeedServer(uploadRate: megabits * 125_000)
        let relay = ProxyRelay(try ProxySettings(kind: .http, host: "127.0.0.1", port: String(server.port), user: "", password: "")) { _ in }
        let port = try await relay.start(port: 0)
        defer { relay.stop() }
        var probe = SpeedProbe(base: URL(string: "http://speed.test/gm")!, relayPort: port)
        probe.seconds = 4
        let numbers = try await probe.measure(.proxy) { _ in }
        #expect(numbers.up > megabits * 0.67 && numbers.up < megabits * 1.33, "\(numbers)")
    }

    @Test func uploadPieceFollowsSpeed() {
        var piece = UploadPiece()
        piece.took(0.001, piece.size)
        #expect(piece.size <= UploadPiece.first * 5 / 4)
        for _ in 0..<40 { piece.took(0.01, piece.size) }
        #expect(piece.size == UploadPiece.range.upperBound)
        for _ in 0..<40 { piece.took(5, piece.size) }
        #expect(piece.size == UploadPiece.range.lowerBound)
        piece.took(0.25, piece.size)
        #expect(piece.size == UploadPiece.range.lowerBound)
    }

    /// Сервер отправляет в другое место: это ошибка, а не замер чужой скорости.
    @Test func redirectIsRefused() async throws {
        let other = try SpeedServer(), server = try SpeedServer(status: 302, location: "http://127.0.0.1:\(other.port)/gm/small")
        await #expect(throws: (any Error).self) { try await probe(server).measure(.vpn) { _ in } }
        #expect(!server.heads.isEmpty && other.heads.isEmpty)
    }

    /// Перенаправлен один запрос из многих: остальные своей скоростью этого не оправдывают.
    @Test(arguments: ["large", "slurp"]) func oneRedirectIsEnough(path: String) async throws {
        let server = try SpeedServer(odd: (path, 2, 302))
        await #expect(throws: (any Error).self) { try await probe(server).measure(.vpn) { _ in } }
    }

    /// Один запрос не удался: его место занимает новое, и число потоков прежнее.
    @Test func brokenStreamIsReplaced() async throws {
        let server = try SpeedServer(odd: ("large", 2, 503)), numbers = try await probe(server).measure(.vpn) { _ in }
        #expect(numbers.down > 1 && server.heads.filter { $0.contains("/large") }.count == SpeedProbe.streams + 1, "\(numbers), \(server.heads.map { $0.prefix(24) })")
    }

    /// Предел данных останавливает замер раньше срока.
    @Test func dataLimit() async throws {
        let server = try SpeedServer()
        var probe = probe(server)
        probe.seconds = 30
        probe.limit = { _ in .init(down: 3_000_000, up: 3_000_000) }
        let start = ContinuousClock.now
        let numbers = try await probe.measure(.vpn) { _ in }
        #expect(ContinuousClock.now - start < .seconds(15))
        // Даже если всё уложилось в пару опросов, ноль - не ответ.
        #expect(numbers.down > 1 && numbers.up > 1, "\(numbers)")
        #expect(SpeedProbe.Limit.of(.proxy).down <= 50_000_000 && SpeedProbe.Limit.of(.proxy).up <= 10_000_000)
    }

    /// Прокси идёт только к посреднику: не слушает никто - ошибка, а не замер напрямую.
    @Test func proxyNeverGoesDirect() async throws {
        let server = try SpeedServer()
        await #expect(throws: (any Error).self) { try await probe(server).measure(.proxy) { _ in } }
        #expect(server.heads.isEmpty)
    }

    @Test func proxyGoesThroughRelay() async throws {
        let server = try SpeedServer()
        // Сервер сам отвечает на CONNECT: достаточно увидеть, что пришли именно так.
        await #expect(throws: (any Error).self) {
            var probe = SpeedProbe(base: URL(string: "https://speed.test/gm")!, relayPort: server.port)
            probe.patience = 2
            _ = try await probe.measure(.proxy) { _ in }
        }
        #expect(server.heads.first?.hasPrefix("CONNECT speed.test:443 ") == true)
    }

    @Test(arguments: ["403", "мимо"]) func refusal(kind: String) async throws {
        let server = try SpeedServer(status: kind == "403" ? 403 : 200)
        var probe = probe(server)
        if kind == "мимо" { probe.base = URL(string: "http://127.0.0.1:9/gm")! }
        await #expect(throws: (any Error).self) { try await probe.measure(.vpn) { _ in } }
    }

    /// Настоящий сервер Apple, до 300 МБ. Только по просьбе: VPNALL_LIVE_SPEED=utun9, имя туннеля VPN.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["VPNALL_LIVE_SPEED"] != nil)) func appleServer() async throws {
        let tunnel = try #require(ProcessInfo.processInfo.environment["VPNALL_LIVE_SPEED"]), before = try #require(InterfaceTraffic.read(tunnel))
        var probe = SpeedProbe()
        // VPNALL_LIVE_DOWN=20: сколько МБ качать, если важна только отправка.
        if let down = ProcessInfo.processInfo.environment["VPNALL_LIVE_DOWN"].flatMap(Int.init) { probe.limit = { .init(down: down * 1_000_000, up: SpeedProbe.Limit.of($0).up) } }
        let start = ContinuousClock.now, numbers = try await probe.measure(.vpn) { _ in }, after = try #require(InterfaceTraffic.read(tunnel))
        print("замер:", numbers, ContinuousClock.now - start, "через туннель, МБ:", (after.tunnel.down - before.tunnel.down) / 1_000_000, (after.tunnel.up - before.tunnel.up) / 1_000_000,
              "через карту:", (after.cards.down - before.cards.down) / 1_000_000, (after.cards.up - before.cards.up) / 1_000_000)
        #expect(numbers.down > 0 && numbers.up > 0 && after.tunnel.down > before.tunnel.down && after.cards.up > before.cards.up)
    }
}

/// Маленький HTTP-сервер: small, large (идёт, пока не закроют) и slurp.
final class SpeedServer: Sendable {
    let port: UInt16
    private let log = OSAllocatedUnfairLock(initialState: [String]()), isOver = OSAllocatedUnfairLock(initialState: false)
    var heads: [String] { log.withLock { $0 } }

    /// `uploadRate` - сколько байт в секунду сервер принимает на все соединения вместе.
    /// `odd` - особый ответ на один запрос: путь, его номер и код.
    init(status: Int = 200, location: String = "", uploadRate: Double? = nil, odd: (path: String, number: Int, code: Int)? = nil) throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in(), size = socklen_t(MemoryLayout<sockaddr_in>.size)
        address.sin_len = UInt8(size); address.sin_family = sa_family_t(AF_INET); address.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, size) == 0 && listen(fd, 64) == 0 && getsockname(fd, $0, &size) == 0 }
        }
        guard bound else { throw POSIXError(.EADDRINUSE) }
        port = UInt16(bigEndian: address.sin_port)
        let (log, isOver) = (log, isOver), free = OSAllocatedUnfairLock(initialState: 0.0)
        /// Очередь байтов: каждый кусок занимает канал на своё время.
        let pace = { @Sendable (count: Int) in
            guard let uploadRate else { usleep(1000); return }
            let now = MonotonicClock.uptime(), end = free.withLock { $0 = max($0, now) + Double(count) / uploadRate; return $0 }
            usleep(UInt32((end - now) * 1_000_000))
        }
        Thread.detachNewThread {
            defer { close(fd) }
            while !isOver.withLock({ $0 }) {
                var waiting = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                guard poll(&waiting, 1, 100) > 0 else { continue }
                let client = accept(fd, nil, nil)
                if client >= 0 { Thread.detachNewThread { Self.serve(client, status, location, log, odd, pace) } }
            }
        }
    }
    deinit { isOver.withLock { $0 = true } }

    private static func serve(_ fd: Int32, _ status: Int, _ location: String, _ log: OSAllocatedUnfairLock<[String]>, _ odd: (path: String, number: Int, code: Int)?, _ pace: (Int) -> Void) {
        defer { close(fd) }
        var on: Int32 = 1, limit = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, 4)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        func send(_ data: Data) -> Bool { data.withUnsafeBytes { bytes in
            var sent = 0
            while sent < bytes.count { let n = write(fd, bytes.baseAddress! + sent, bytes.count - sent); if n <= 0 { return false }; sent += n }
            return true
        } }
        var rest = Data(), buffer = [UInt8](repeating: 0, count: 65536)
        func more() -> Bool { let n = read(fd, &buffer, buffer.count); if n > 0 { rest.append(contentsOf: buffer[..<n]) }; return n > 0 }
        while true {
            while rest.range(of: Data("\r\n\r\n".utf8)) == nil { guard more() else { return } }
            let end = rest.range(of: Data("\r\n\r\n".utf8))!.upperBound, head = String(decoding: rest[..<end], as: UTF8.self)
            rest = Data(rest[end...])
            let all = log.withLock { $0.append(head); return $0 }
            if let odd, head.contains("/\(odd.path)"), all.count(where: { $0.contains("/\(odd.path)") }) == odd.number {
                _ = send(Data("HTTP/1.1 \(odd.code) No\r\nLocation: http://127.0.0.1:9/\r\nContent-Length: 0\r\n\r\n".utf8))
                return
            }
            guard !head.hasPrefix("CONNECT"), status == 200 else { _ = send(Data("HTTP/1.1 \(status == 200 ? 502 : status) No\r\n\(location.isEmpty ? "" : "Location: \(location)\r\n")Content-Length: 0\r\n\r\n".utf8)); return }
            if head.contains("/large") {
                guard send(Data("HTTP/1.1 200 OK\r\nContent-Length: 100000000000\r\n\r\n".utf8)) else { return }
                // Не во всю силу: соседние проверки тоже хотят работать.
                while send(Data(count: 65536)) { usleep(2000) }
                return
            }
            var left = head.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("content-length:") }.flatMap { Int($0.dropFirst(15).trimmingCharacters(in: .whitespaces)) } ?? 0
            while left > 0 {
                if rest.isEmpty { guard more() else { return } }
                pace(rest.count)
                left -= rest.count; rest = Data()
            }
            guard send(Data("HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\nx".utf8)) else { return }
        }
    }
}
