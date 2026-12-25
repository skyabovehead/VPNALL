import Foundation
import os
import Testing
@testable import ProxyRelay

/// Блокирующий клиент вне пула Swift Concurrency.
func background<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { continuation in Thread.detachNewThread { continuation.resume(returning: body()) } }
}

final class Reports: Sendable {
    private let list = OSAllocatedUnfairLock<[ProxyFailure?]>(initialState: [])
    func add(_ value: ProxyFailure?) { list.withLock { $0.append(value) } }
    var all: [ProxyFailure?] { list.withLock { $0 } }
}

@Suite struct ProxyRelayTests {
    let reports = Reports()

    private func settings(_ kind: ProxySettings.Kind, _ port: UInt16, _ login: String? = nil) throws -> ProxySettings {
        let pair = login?.split(separator: ":", maxSplits: 1).map(String.init) ?? ["", ""]
        return try ProxySettings(kind: kind, host: "127.0.0.1", port: String(port), user: pair[0], password: pair[1])
    }

    private func relay(_ settings: ProxySettings, limit: Double = 5, headDeadline: Double = 5) async throws -> (ProxyRelay, UInt16) {
        let relay = ProxyRelay(Upstream(settings: settings, limit: limit), headDeadline: headDeadline) { [reports] in reports.add($0) }
        return (relay, try await relay.start(port: 0))
    }

    /// Отправить и дочитать до конца.
    private func talk(_ port: UInt16, _ text: String) async -> String {
        await background {
            guard let wire = Wire(port: port) else { return "нет соединения" }
            defer { wire.close() }
            wire.send(text)
            return String(decoding: wire.toEnd(), as: UTF8.self)
        }
    }

    private func isWaiting(_ limit: Double = 5, _ condition: () -> Bool) async -> Bool {
        let end = Date() + limit
        while !condition() { if Date() > end { return false }; try? await Task.sleep(for: .milliseconds(10)) }
        return true
    }

    static let ways: [(FakeProxy.Kind, ProxySettings.Kind, String?)] = [
        (.http, .http, nil), (.http, .http, "имя:па:роль"), (.socks5, .socks5, nil), (.socks5, .socks5, "имя:па:роль"),
    ]

    /// Мегабайт туда и обратно без потерь, и данные, посланные вместе с заголовком, не теряются.
    @Test(arguments: ways)
    func tunnelCarriesEverything(fake: FakeProxy.Kind, kind: ProxySettings.Kind, login: String?) async throws {
        let proxy = try FakeProxy(fake, login: login)
        let (relay, port) = try await relay(settings(kind, proxy.port, login))
        defer { relay.stop() }
        let sent = (0..<1_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31) }
        let (head, back) = await background { () -> (String?, [UInt8]) in
            guard let wire = Wire(port: port) else { return (nil, []) }
            defer { wire.close() }
            wire.send(Array("CONNECT example.com:443 HTTP/1.1\r\nHost: example.com:443\r\n\r\n".utf8) + sent[..<100])
            let head = wire.head()
            // Пишем и читаем одновременно, иначе обе стороны упёрлись бы в полные буферы.
            nonisolated(unsafe) let writer = wire
            Thread.detachNewThread { writer.send(Array(sent[100...])); writer.finish() }
            return (head, wire.toEnd())
        }
        #expect(head == "HTTP/1.1 200 Connection established\r\n\r\n")
        #expect(back.count == sent.count && back == sent, "вернулось \(back.count), совпадает начало: \(back == Array(sent.prefix(back.count)))")
        // Имя сайта ушло прокси как есть: на этом Mac его никто не искал.
        #expect(proxy.sites == ["example.com:443"] && proxy.logins == (login.map { [$0] } ?? []))
        #expect(reports.all == [nil])
        #expect(await isWaiting { relay.sessionCount == 0 })
    }

    @Test(arguments: ways)
    func plainRequest(fake: FakeProxy.Kind, kind: ProxySettings.Kind, login: String?) async throws {
        let proxy = try FakeProxy(fake, login: login)
        let (relay, port) = try await relay(settings(kind, proxy.port, login))
        defer { relay.stop() }
        let answer = await talk(port, "GET http://example.com/a?b HTTP/1.1\r\nHost: evil\r\nProxy-Authorization: Basic чужой\r\n\r\n".replacingOccurrences(of: "чужой", with: "eDp5")
            .replacingOccurrences(of: "\r\n\r\n", with: "\r\nProxy-Connection: keep-alive\r\nConnection: keep-alive\r\nAccept: */*\r\n\r\n"))
        #expect(answer.hasSuffix("\r\n\r\nok"))
        let head = try #require(proxy.heads.first)
        #expect(head.hasPrefix(kind == .http ? "GET http://example.com/a?b HTTP/1.1\r\n" : "GET /a?b HTTP/1.1\r\n"))
        #expect(head.contains("\r\nHost: example.com\r\n") && head.contains("\r\nConnection: close\r\n") && head.contains("\r\nAccept: */*\r\n"))
        #expect(!head.contains("eDp5") && !head.contains("keep-alive") && !head.contains("evil"))
        // Сайту пароль прокси не достаётся.
        #expect(head.contains("Proxy-Authorization") == (kind == .http && login != nil))
    }

    @Test(arguments: [FakeProxy.Kind.http, .socks5])
    func wrongLogin(fake: FakeProxy.Kind) async throws {
        let proxy = try FakeProxy(fake, login: "a:b"), kind: ProxySettings.Kind = fake == .http ? .http : .socks5
        for login in ["a:c", nil] {
            let (relay, port) = try await relay(settings(kind, proxy.port, login))
            defer { relay.stop() }
            #expect(await talk(port, "CONNECT example.com:443 HTTP/1.1\r\n\r\n").hasPrefix("HTTP/1.1 502 "))
            // Браузер не должен увидеть 407 и сам спрашивать пароль.
            let plain = await talk(port, "GET http://example.com/ HTTP/1.1\r\n\r\n")
            #expect(plain.hasPrefix("HTTP/1.1 502 ") && plain.contains("логин или пароль"))
            #expect(try await ProxyRelay.check(Upstream(settings: settings(kind, proxy.port, login)), site: "example.com") == .badLogin)
        }
        #expect(reports.all.contains(.badLogin))
    }

    @Test func refusedSiteIsNotProxyFailure() async throws {
        for (fake, kind) in [(FakeProxy.Kind.http, ProxySettings.Kind.http), (.socks5, .socks5)] {
            let proxy = try FakeProxy(fake)
            let (relay, port) = try await relay(settings(kind, proxy.port))
            defer { relay.stop() }
            #expect(await talk(port, "CONNECT blocked.test:443 HTTP/1.1\r\n\r\n").hasPrefix("HTTP/1.1 502 "))
        }
        #expect(reports.all == [nil, nil])
    }

    /// Главное: без прокси сайт не открывается, а не открывается напрямую.
    @Test func neverGoesDirect() async throws {
        let site = try FakeProxy(.http), dead = try FakeProxy(.http).port
        let (relay, port) = try await relay(settings(.http, dead))
        defer { relay.stop() }
        for text in ["CONNECT 127.0.0.1:\(site.port) HTTP/1.1\r\n\r\n", "GET http://127.0.0.1:\(site.port)/ HTTP/1.1\r\n\r\n"] {
            #expect(await talk(port, text).hasPrefix("HTTP/1.1 502 "))
        }
        #expect(site.sites.isEmpty && reports.all == [.unreachable, .unreachable])
    }

    @Test func wrongKindAndSilence() async throws {
        let garbage = try FakeProxy(.garbage), silent = try FakeProxy(.silent)
        for kind in ProxySettings.Kind.allCases {
            #expect(try await ProxyRelay.check(Upstream(settings: settings(kind, garbage.port), limit: 5), site: "example.com") == .notAProxy)
            let started = Date()
            #expect(try await ProxyRelay.check(Upstream(settings: settings(kind, silent.port), limit: 0.3), site: "example.com") == (kind == .http ? .silent : .unreachable))
            #expect(Date().timeIntervalSince(started) < 5)
        }
        let good = try FakeProxy(.socks5, login: "a:b")
        #expect(try await ProxyRelay.check(Upstream(settings: settings(.socks5, good.port, "a:b")), site: "example.com") == nil)
    }

    /// Прокси ждёт мёртвый сайт дольше нашего срока. После входа по SOCKS5 виноват сайт, по HTTP этого не узнать.
    @Test(arguments: ["dead.test", "closed.test"])
    func deadSiteIsNotDeadProxy(site: String) async throws {
        for (fake, kind, expected) in [(FakeProxy.Kind.http, ProxySettings.Kind.http, ProxyFailure.silent), (.socks5, .socks5, .siteRefused)] {
            let proxy = try FakeProxy(fake, login: "a:b")
            #expect(try await ProxyRelay.check(Upstream(settings: settings(kind, proxy.port, "a:b"), limit: 0.5), site: site) == expected)
        }
    }

    @Test func badRequestsAreRefused() async throws {
        let proxy = try FakeProxy(.http)
        let (relay, port) = try await relay(settings(.http, proxy.port), headDeadline: 0.5)
        defer { relay.stop() }
        // Страница из браузера может обратиться к посреднику только обычным путём: такое не проходит.
        for text in ["GET / HTTP/1.1\r\n\r\n", "POST /x HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", "CONNECT example.com HTTP/1.1\r\n\r\n",
                     "CONNECT a b:1 HTTP/1.1\r\n\r\n", "CONNECT e.com:0 HTTP/1.1\r\n\r\n", "CONNECT e.com:99999 HTTP/1.1\r\n\r\n",
                     "CONNECT e.com:443 HTTP/1.1\r\nX: 1\nY: 2\r\n\r\n", "GET ftp://e.com/ HTTP/1.1\r\n\r\n", "GET http://u:p@e.com/ HTTP/1.1\r\n\r\n", "\r\n\r\n"] {
            #expect(await talk(port, text).hasPrefix("HTTP/1.1 400 "), "\(text)")
        }
        // Недосказанный и бесконечный заголовок соединение не держат.
        #expect(await talk(port, "CONNECT e.com:443 HTTP/1.1\r\n") == "")
        _ = await talk(port, String(repeating: "x", count: 200_000))
        #expect(proxy.sites.isEmpty)
        #expect(await isWaiting { relay.sessionCount == 0 })
    }

    @Test func stopBreaksConnectionsAndFreesPort() async throws {
        let proxy = try FakeProxy(.socks5)
        let (first, port) = try await relay(settings(.socks5, proxy.port))
        let wire = try #require(Wire(port: port))
        defer { wire.close() }
        wire.send("CONNECT e.com:443 HTTP/1.1\r\n\r\n")
        nonisolated(unsafe) let shared = wire
        #expect(await background { shared.head() } != nil)
        first.stop()
        #expect(await background { shared.toEnd() }.isEmpty)
        #expect(first.sessionCount == 0)
        let second = ProxyRelay(try settings(.socks5, proxy.port)) { _ in }
        var isStarted = false
        for _ in 0..<50 where !isStarted {
            isStarted = (try? await second.start(port: port)) != nil
            if !isStarted { try await Task.sleep(for: .milliseconds(50)) }
        }
        #expect(isStarted)
        // Порт занят другим - честная ошибка, а не молчание.
        await #expect(throws: (any Error).self) { try await ProxyRelay(self.settings(.socks5, proxy.port)) { _ in }.start(port: port) }
        second.stop()
    }

    @Test func listensOnlyOnLoopback() async throws {
        let (relay, port) = try await relay(settings(.http, 1))
        defer { relay.stop() }
        var addresses: UnsafeMutablePointer<ifaddrs>?
        getifaddrs(&addresses)
        defer { freeifaddrs(addresses) }
        for item in sequence(first: addresses, next: { $0?.pointee.ifa_next }).compactMap({ $0?.pointee.ifa_addr }) where item.pointee.sa_family == sa_family_t(AF_INET) {
            var address = item.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
            guard UInt32(bigEndian: address.sin_addr.s_addr) >> 24 != 127 else { continue }
            address.sin_port = port.bigEndian
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            defer { close(fd) }
            _ = fcntl(fd, F_SETFL, O_NONBLOCK)
            _ = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
            var ready = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0), code: Int32 = 0, size = socklen_t(4)
            poll(&ready, 1, 300)
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &code, &size)
            #expect(ready.revents & Int16(POLLOUT) == 0 || code != 0 || ready.revents & Int16(POLLHUP) != 0)
        }
    }

    /// Браузер открывает десятки соединений сразу.
    @Test func manyAtOnce() async throws {
        let proxy = try FakeProxy(.socks5, login: "a:b")
        let (relay, port) = try await relay(settings(.socks5, proxy.port, "a:b"), limit: 20)
        defer { relay.stop() }
        let good = await withTaskGroup(of: Bool.self) { group in
            for number in 0..<60 {
                group.addTask {
                    await background {
                        guard let wire = Wire(port: port) else { return false }
                        defer { wire.close() }
                        wire.send("CONNECT s\(number).com:443 HTTP/1.1\r\n\r\n")
                        guard wire.head() != nil else { return false }
                        wire.send("привет \(number)"); wire.finish()
                        return String(decoding: wire.toEnd(), as: UTF8.self) == "привет \(number)"
                    }
                }
            }
            return await group.reduce(into: 0) { $0 += $1 ? 1 : 0 }
        }
        #expect(good == 60)
    }
}

@Suite struct ProxySettingsTests {
    private func problem(_ kind: ProxySettings.Kind = .http, _ host: String = "a.com", _ port: String = "80", _ user: String = "", _ password: String = "") -> ProxySettings.Problem? {
        do throws(ProxySettings.Problem) { _ = try ProxySettings(kind: kind, host: host, port: port, user: user, password: password); return nil } catch { return error }
    }

    @Test func validation() {
        #expect(problem() == nil && problem(.socks5, " 192.0.2.1 ", " 1080 ", "u", "p") == nil)
        for host in ["", "a b", "a/b", "a\r\nX: 1", "http://a", "пример.рф", "-a", String(repeating: "a", count: 254)] { #expect(problem(.http, host) == .host) }
        for port in ["", "0", "65536", "-1", "+80", "80x", "٣"] { #expect(problem(.http, "a.com", port) == .port) }
        #expect(problem(.http, "a.com", "80", "a:b", "p") == .login && problem(.socks5, "a.com", "80", "a:b", "p") == nil)
        #expect(problem(.http, "a.com", "80", "", "p") == .login && problem(.socks5, "a.com", "80", "u", "") == .login)
        #expect(problem(.http, "a.com", "80", "u", "p\r\nX: 1") == .login)
        #expect(problem(.socks5, "a.com", "80", "u", String(repeating: "я", count: 128)) == .login)
    }

    @Test(arguments: [
        ("192.0.2.1:8080", ProxySettings.Kind.http, "192.0.2.1", "8080", "", ""),
        ("192.0.2.1:8080:user:pa:ss", .http, "192.0.2.1", "8080", "user", "pa:ss"),
        ("user:pa@ss@p.example.com:1080", .http, "p.example.com", "1080", "user", "pa@ss"),
        (" socks5://user:pass@p.example.com:1080/ ", .socks5, "p.example.com", "1080", "user", "pass"),
        ("http://p.example.com:3128", .http, "p.example.com", "3128", "", ""),
    ])
    func pastedLine(text: String, kind: ProxySettings.Kind, host: String, port: String, user: String, password: String) {
        var draft = ProxyDraft()
        draft.host = text
        draft.spreadAddress()
        #expect(draft.kind == kind && draft.host == host && draft.port == port && draft.user == user && draft.password == password)
    }

    @Test(arguments: ["", "p.example.com", "ftp://a:1", "a:b", "a:1:u", "::1"])
    func otherTextStays(text: String) {
        var draft = ProxyDraft(), same = draft
        draft.host = text; same.host = text
        draft.spreadAddress()
        #expect(draft == same)
    }

    @Test func address() throws {
        #expect(Upstream.address("192.0.2.1") == [1, 192, 0, 2, 1] && Upstream.address("::1").count == 17)
        #expect(Upstream.address("a.com") == [3, 5] + Array("a.com".utf8))
        #expect(HTTPHead(Data("CONNECT [::1]:443 HTTP/1.1\r\n\r\n".utf8))?.host == "::1")
    }
}
