import Foundation
import os

/// Подставной прокси на обычных сокетах: свой, независимый от посредника разбор обоих протоколов.
/// Соединив, сам играет сайт: возвращает всё, что получил. На обычный HTTP отвечает «ok».
final class FakeProxy: Sendable {
    enum Kind { case http, socks5, garbage, silent }
    struct Seen { var sites: [String] = [], heads: [String] = [], logins: [String] = [] }

    let port: UInt16
    private let isOver = OSAllocatedUnfairLock(initialState: false), closed = DispatchSemaphore(value: 0)
    private let seen = OSAllocatedUnfairLock(initialState: Seen())
    var sites: [String] { seen.withLock { $0.sites } }
    var heads: [String] { seen.withLock { $0.heads } }
    var logins: [String] { seen.withLock { $0.logins } }

    /// `login` - «имя:пароль», которые прокси требует. Сайт blocked.test он не открывает, о dead.test молчит, на closed.test обрывает связь.
    init(_ kind: Kind, login: String? = nil) throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var address = loopback(0), size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, size) == 0 && listen(fd, 128) == 0 && getsockname(fd, $0, &size) == 0 }
        }
        guard bound else { throw POSIXError(.EADDRINUSE) }
        port = UInt16(bigEndian: address.sin_port)
        let (seen, isOver, closed) = (seen, isOver, closed)
        Thread.detachNewThread {
            // Закрывает сокет тот же поток, что и принимает: иначе он мог бы принять соединение соседней проверки, получившей тот же номер.
            defer { close(fd); closed.signal() }
            while !isOver.withLock({ $0 }) {
                var waiting = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                guard poll(&waiting, 1, 20) > 0 else { continue }
                let client = accept(fd, nil, nil)
                guard client >= 0 else { return }
                Thread.detachNewThread { Self.serve(Wire(client), kind, login, seen) }
            }
        }
    }
    /// Возвращается, когда порт уже свободен: проверкам нужен по-настоящему мёртвый прокси.
    deinit { isOver.withLock { $0 = true }; closed.wait() }

    /// Сайт, который хочет продолжать: сперва «100 Continue», потом возвращает тело. Лишнее после тела записывает как ещё один заголовок.
    private static func keep(_ wire: Wire, _ seen: OSAllocatedUnfairLock<Seen>) {
        wire.send("HTTP/1.1 100 Continue\r\n\r\n")
        let body = wire.exactly(4) ?? [], extra = wire.leftover
        if !extra.isEmpty { seen.withLock { $0.heads.append(String(decoding: extra, as: UTF8.self)) } }
        wire.send("HTTP/1.1 200 OK\r\nContent-Length: 4\r\nConnection: keep-alive\r\nKeep-Alive: timeout=5\r\n\r\n" + String(decoding: body, as: UTF8.self))
    }

    /// Сайт с WebSocket: соглашается и дальше возвращает всё, что получил.
    private static func webSocket(_ wire: Wire) {
        wire.send("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n")
        wire.echo()
    }

    /// Сайт без WebSocket: обычный ответ, а закрывать соединение оставляет программе.
    private static func noSocket(_ wire: Wire, _ seen: OSAllocatedUnfairLock<Seen>) {
        wire.send("HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: keep-alive\r\n\r\n")
        let extra = wire.toEnd()
        if !extra.isEmpty { seen.withLock { $0.heads.append(String(decoding: extra, as: UTF8.self)) } }
    }

    private static func serve(_ wire: Wire, _ kind: Kind, _ login: String?, _ seen: OSAllocatedUnfairLock<Seen>) {
        defer { wire.close() }
        switch kind {
        case .silent: _ = wire.toEnd()
        case .garbage: _ = wire.some(); wire.send("SSH-2.0-x\r\n\r\n")
        case .http:
            guard let head = wire.head() else { return }
            let lines = head.components(separatedBy: "\r\n"), first = lines[0].components(separatedBy: " ")
            let given = lines.first { $0.hasPrefix("Proxy-Authorization: Basic ") }
                .flatMap { Data(base64Encoded: String($0.dropFirst(27))) }.map { String(decoding: $0, as: UTF8.self) }
            seen.withLock { $0.heads.append(head); $0.sites.append(first[1]); if let given { $0.logins.append(given) } }
            guard login == nil || given == login else { return wire.send("HTTP/1.1 407 Proxy Authentication Required\r\nProxy-Authenticate: Basic realm=x\r\nContent-Length: 0\r\n\r\n") }
            guard !first[1].contains("blocked.test") else { return wire.send("HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n") }
            if first[1].contains("dead.test") { _ = wire.toEnd(); return }
            guard !first[1].contains("closed.test") else { return }
            if first[1].contains("keep.test") { return keep(wire, seen) }
            if first[1].contains("ws.test") { return webSocket(wire) }
            if first[1].contains("nows.example") { return noSocket(wire, seen) }
            if first[0] == "CONNECT" { wire.send("HTTP/1.1 200 OK\r\nX-Proxy: 1\r\n\r\n"); wire.echo() }
            else { wire.send("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok") }
        case .socks5:
            guard let hello = wire.exactly(2), hello[0] == 5, let methods = wire.exactly(Int(hello[1])) else { return }
            if let login {
                guard methods.contains(2) else { return wire.send([5, 0xFF]) }
                wire.send([5, 2])
                guard let user = wire.exactly(2).flatMap({ wire.exactly(Int($0[1])) }),
                      let password = wire.exactly(1).flatMap({ wire.exactly(Int($0[0])) }) else { return }
                let given = String(decoding: user + [0x3A] + password, as: UTF8.self)
                seen.withLock { $0.logins.append(given) }
                guard given == login else { return wire.send([1, 1]) }
                wire.send([1, 0])
            } else { wire.send([5, 0]) }
            guard let ask = wire.exactly(4) else { return }
            let host: String
            switch ask[3] {
            case 1: host = wire.exactly(4)!.map(String.init).joined(separator: ".")
            case 3: host = String(decoding: wire.exactly(Int(wire.exactly(1)![0]))!, as: UTF8.self)
            default: host = "v6:\(wire.exactly(16)!.last!)"
            }
            guard let port = wire.exactly(2) else { return }
            let site = "\(host):\(Int(port[0]) << 8 | Int(port[1]))"
            seen.withLock { $0.sites.append(site) }
            guard host != "blocked.test" else { return wire.send([5, 2, 0, 1, 0, 0, 0, 0, 0, 0]) }
            if host == "dead.test" { _ = wire.toEnd(); return }
            guard host != "closed.test" else { return }
            // Адрес в ответе именем: редкий, но законный вид.
            wire.send([5, 0, 0, 3, 4] + Array("exit".utf8) + [1, 2])
            if port == [0, 80] { let head = wire.head() ?? ""; seen.withLock { $0.heads.append(head) }; if host == "keep.test" { return keep(wire, seen) }; if host == "ws.test" { return webSocket(wire) }; if host == "nows.example" { return noSocket(wire, seen) }; wire.send("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok") }
            else { wire.echo() }
        }
    }
}

func loopback(_ port: UInt16) -> sockaddr_in {
    sockaddr_in(sin_len: UInt8(MemoryLayout<sockaddr_in>.size), sin_family: sa_family_t(AF_INET), sin_port: port.bigEndian,
                sin_addr: in_addr(s_addr: UInt32(0x7F00_0001).bigEndian), sin_zero: (0, 0, 0, 0, 0, 0, 0, 0))
}

/// Блокирующий сокет с пределом ожидания 10 с.
final class Wire {
    private let fd: Int32
    private var rest: [UInt8] = []

    init(_ fd: Int32) {
        self.fd = fd
        var on: Int32 = 1, limit = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, 4)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
    }
    convenience init?(port: UInt16) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var address = loopback(port)
        let code = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard code == 0 else { Darwin.close(fd); return nil }
        self.init(fd)
    }
    func close() { Darwin.close(fd) }
    var leftover: [UInt8] { rest }
    func finish() { shutdown(fd, SHUT_WR) }

    func send(_ text: String) { send(Array(text.utf8)) }
    func send(_ bytes: [UInt8]) {
        var sent = 0
        while sent < bytes.count {
            let count = bytes[sent...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            guard count > 0 else { return }
            sent += count
        }
    }
    func some() -> [UInt8] {
        if !rest.isEmpty { defer { rest = [] }; return rest }
        var buffer = [UInt8](repeating: 0, count: 65536)
        let count = Darwin.read(fd, &buffer, buffer.count)
        return count > 0 ? Array(buffer[..<count]) : []
    }
    func exactly(_ count: Int) -> [UInt8]? {
        while rest.count < count { let had = rest; rest = []; let more = some(); rest = had + more; if more.isEmpty { return nil } }
        defer { rest.removeFirst(count) }
        return Array(rest[..<count])
    }
    func head() -> String? {
        var bytes: [UInt8] = []
        while !bytes.suffix(4).elementsEqual([13, 10, 13, 10]) { guard let next = exactly(1) else { return nil }; bytes += next }
        return String(decoding: bytes, as: UTF8.self)
    }
    func toEnd() -> [UInt8] { var all: [UInt8] = []; while true { let more = some(); if more.isEmpty { return all }; all += more } }
    func echo() { while true { let data = some(); if data.isEmpty { return finish() }; send(data) } }
}
