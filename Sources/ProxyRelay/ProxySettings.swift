import Foundation

/// Прокси, к которому можно подключиться: вместе с паролем.
public struct ProxySettings: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, CaseIterable, Sendable {
        case http, socks5
        public var title: String { self == .http ? "HTTP" : "SOCKS5" }
    }
    public enum Problem: Error, Equatable, Sendable { case host, port, login, secure }

    public let kind: Kind
    public let host: String
    public let port: UInt16
    public let user: String
    public let password: String

    /// Значения попадают в заголовок HTTP и в кадр SOCKS5, поэтому здесь отсекается всё, что могло бы их испортить.
    public init(kind: Kind, host: String, port: String, user: String, password: String) throws(Problem) {
        let host = host.trimmingCharacters(in: .whitespaces), port = port.trimmingCharacters(in: .whitespaces)
        // Входа на прокси по TLS здесь нет, а без него пароль ушёл бы открытым, хотя адрес обещает обратное.
        guard !host.lowercased().hasPrefix("https://") else { throw .secure }
        guard (1...253).contains(host.utf8.count), host.utf8.allSatisfy(Self.isHostByte), !host.hasPrefix("-"), !host.hasPrefix(".") else { throw .host }
        guard port.utf8.allSatisfy({ (0x30...0x39).contains($0) }), let number = UInt16(port), number > 0 else { throw .port }
        let isClean = { (text: String) in text.utf8.count <= 255 && text.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value != 0x7F } }
        guard isClean(user), isClean(password), !user.isEmpty || password.isEmpty else { throw .login }
        // SOCKS5 не передаёт пустой пароль, а в HTTP двоеточие отделяет имя от пароля.
        guard kind == .http ? !user.contains(":") : (user.isEmpty || !password.isEmpty) else { throw .login }
        (self.kind, self.host, self.port, self.user, self.password) = (kind, host, number, user, password)
    }

    private static func isHostByte(_ byte: UInt8) -> Bool {
        switch byte { case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2D, 0x2E, 0x5F: true; default: false }
    }

    /// Без логина и пароля: это можно показывать.
    public var address: String { "\(host):\(port)" }
}

/// То, что сейчас набрано в форме.
public struct ProxyDraft: Equatable, Sendable {
    public var kind = ProxySettings.Kind.http
    public var host = "", port = "", user = "", password = ""
    public var remembersPassword = false
    public init() {}
    public init(_ proxy: SavedProxy) {
        (kind, host, port, user, password) = (proxy.kind, proxy.host, String(proxy.port), proxy.user, proxy.password ?? "")
        remembersPassword = proxy.remembersPassword
    }

    public func settings() throws(ProxySettings.Problem) -> ProxySettings {
        try ProxySettings(kind: kind, host: host, port: port, user: user, password: password)
    }

    /// Продавцы дают прокси одной строкой. Если в поле адреса вставили её целиком, раскладываем по полям:
    /// `адрес:порт`, `адрес:порт:логин:пароль`, `логин:пароль@адрес:порт`, то же с `http://` или `socks5://`.
    public mutating func spreadAddress() {
        var text = Substring(host.trimmingCharacters(in: .whitespacesAndNewlines))
        var found = self
        if let scheme = text.range(of: "://") {
            switch text[..<scheme.lowerBound].lowercased() {
            case "http": found.kind = .http
            case "socks5", "socks5h", "socks": found.kind = .socks5
            default: return
            }
            text = text[scheme.upperBound...]
            if text.hasSuffix("/") { text = text.dropLast() }
        }
        var login: Substring?
        if let at = text.lastIndex(of: "@") { login = text[..<at]; text = text[text.index(after: at)...] }
        let parts = text.split(separator: ":", maxSplits: 3, omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2 || (parts.count == 4 && login == nil), UInt16(parts[1]) != nil else { return }
        (found.host, found.port) = (parts[0], parts[1])
        if parts.count == 4 { (found.user, found.password) = (parts[2], parts[3]) }
        if let login {
            let pair = login.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            (found.user, found.password) = (pair[0], pair.count == 2 ? pair[1] : "")
        }
        self = found
    }
}
