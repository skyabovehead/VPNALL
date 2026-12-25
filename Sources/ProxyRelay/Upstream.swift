import Foundation

/// Вход на прокси владельца и просьба соединить с сайтом. Имя сайта передаётся как есть: адрес по нему ищет сам прокси.
struct Upstream: Sendable {
    let settings: ProxySettings
    var limit: Double = 20

    /// Соединение, по которому дальше идут данные сайта.
    func connect(to host: String, _ port: UInt16) async throws -> Link {
        let link = try await Link.open(host: settings.host, port: settings.port)
        // Чем считать молчание: зависит от того, до чего дошёл разговор. О мёртвом сайте прокси может думать полминуты.
        var silence = ProxyFailure.unreachable
        do {
            try await within(limit, link.connection) {
                switch settings.kind {
                case .http: try await askHTTP(link, host, port, &silence)
                case .socks5: try await askSOCKS(link, host, port, &silence)
                }
            }
            return link
        } catch {
            link.connection.cancel()
            let failure = error as? ProxyFailure ?? .unreachable
            throw failure == .unreachable ? silence : failure
        }
    }

    /// Готовый заголовок или пусто, если входить не нужно.
    var authorization: String {
        settings.user.isEmpty ? "" : "Proxy-Authorization: Basic \(Data("\(settings.user):\(settings.password)".utf8).base64EncodedString())\r\n"
    }

    private func askHTTP(_ link: Link, _ host: String, _ port: UInt16, _ silence: inout ProxyFailure) async throws {
        let site = host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
        try await link.connection.send(Data("CONNECT \(site) HTTP/1.1\r\nHost: \(site)\r\n\(authorization)\r\n".utf8))
        silence = .silent
        switch HTTPHead.status(try await link.readHead()) {
        case .some(200..<300): return
        case 407: throw ProxyFailure.badLogin
        case nil: throw ProxyFailure.notAProxy
        default: throw ProxyFailure.siteRefused
        }
    }

    private func askSOCKS(_ link: Link, _ host: String, _ port: UInt16, _ silence: inout ProxyFailure) async throws {
        let user = Array(settings.user.utf8), password = Array(settings.password.utf8)
        // Предлагаем и вход без пароля: часть прокси узнаёт владельца по адресу.
        try await link.connection.send(Data(user.isEmpty ? [5, 1, 0] : [5, 2, 0, 2]))
        let choice = try await link.read(2)
        guard choice[0] == 5 else { throw ProxyFailure.notAProxy }
        switch choice[1] {
        case 0: break
        case 2 where !user.isEmpty:
            try await link.connection.send(Data([1, UInt8(user.count)] + user + [UInt8(password.count)] + password))
            guard try await link.read(2)[1] == 0 else { throw ProxyFailure.badLogin }
        default: throw ProxyFailure.badLogin
        }
        // Вход принят: прокси жив, и всё дальнейшее молчание - про сайт.
        silence = .siteRefused
        try await link.connection.send(Data([5, 1, 0] + Self.address(host) + [UInt8(port >> 8), UInt8(port & 0xFF)]))
        let reply = try await link.read(4)
        guard reply[0] == 5 else { throw ProxyFailure.notAProxy }
        guard reply[1] == 0 else { throw ProxyFailure.siteRefused }
        // Адрес, с которого пойдёт прокси, не нужен, но дочитать его надо.
        switch reply[3] {
        case 1: _ = try await link.read(4 + 2)
        case 4: _ = try await link.read(16 + 2)
        case 3: _ = try await link.read(Int(try await link.read(1)[0]) + 2)
        default: throw ProxyFailure.notAProxy
        }
    }

    static func address(_ host: String) -> [UInt8] {
        var v4 = in_addr(), v6 = in6_addr()
        if inet_pton(AF_INET, host, &v4) == 1 { return [1] + withUnsafeBytes(of: &v4) { Array($0) } }
        if inet_pton(AF_INET6, host, &v6) == 1 { return [4] + withUnsafeBytes(of: &v6) { Array($0) } }
        let name = Array(host.utf8.prefix(255))
        return [3, UInt8(name.count)] + name
    }
}
