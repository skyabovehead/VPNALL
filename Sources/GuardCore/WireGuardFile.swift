import Foundation

/// Файл WireGuard, который добавляют через приложение. Правила те же, что у `parse_conf` в vpn-guard.sh: последнее слово за ним,
/// а здесь файл проверяется заранее, чтобы назвать причину до запроса пароля.
///
/// Мосту уходит не сам файл, а только разобранные значения: лишнее из него до root не доходит.
public struct WireGuardFile: Equatable, Sendable {
    public static let maxBytes = 16 * 1024

    public enum Problem: Error, Equatable, Sendable {
        case unreadable, notWireGuard, manyPeers, noKey, noAddress, noDNS, partial, badEndpoint, badMTU
        case commands
        case unsupported(String)
        case unknownHost(String)

        public var text: String {
            switch self {
            case .unreadable: tr("Файл не прочитать.", "The file cannot be read.")
            case .notWireGuard: tr("Это не файл WireGuard.", "This is not a WireGuard file.")
            case .manyPeers: tr("В файле должен быть ровно один сервер (Peer).", "The file must have exactly one server (Peer).")
            case .noKey: tr("В файле нет верного ключа.", "The file has no valid key.")
            case .noAddress: tr("В файле нет адреса IPv4 (Address).", "The file has no IPv4 address (Address).")
            case .noDNS: tr("В файле нет DNS с адресом IPv4. Добавь строку DNS: какой указать, знает владелец сервера.",
                            "The file has no IPv4 DNS. Add a DNS line: the server owner knows which one to use.")
            case .partial: tr("Этот VPN пропускает только часть интернета: в AllowedIPs нет 0.0.0.0/0.",
                              "This VPN carries only part of the internet: AllowedIPs has no 0.0.0.0/0.")
            case .badEndpoint: tr("Непонятный адрес сервера (Endpoint).", "The server address (Endpoint) is not valid.")
            case .badMTU: tr("MTU должен быть от 1280 до 1500.", "MTU must be from 1280 to 1500.")
            case .commands: tr("В файле есть команды для запуска (PostUp и подобные). Защита такие файлы не принимает.",
                               "The file contains commands to run (PostUp and similar). The protection does not accept such files.")
            case .unsupported(let name): tr("Защита не знает настройку «\(name)».", "The protection does not know the “\(name)” setting.")
            case .unknownHost(let host): tr("Не удалось узнать IP-адрес сервера \(host).", "Could not find the IP address of server \(host).")
            }
        }
    }

    /// Имя сервера, как его пишет Proton: `US-MA#301`. nil: в файле его нет.
    public var label: String?
    /// Адрес сервера: IPv4 или имя, которое ещё нужно превратить в IPv4.
    public var host: String
    private let port: Int
    private let privateKey, publicKey, address: String
    private let presharedKey, mtu: String?
    private let dns: [String]

    public init(_ text: String) throws(Problem) {
        var section = "", values: [String: String] = [:], peers = 0, interfaces = 0
        label = text.split(whereSeparator: \.isNewline).lazy.compactMap { Self.label(in: $0) }.first
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.prefix { $0 != "#" }.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasPrefix("[") {
                switch line.lowercased() {
                case "[interface]": section = "i."; interfaces += 1
                case "[peer]": section = "p."; peers += 1
                default: throw .notWireGuard
                }
                continue
            }
            guard let equals = line.firstIndex(of: "="), !section.isEmpty else { throw .notWireGuard }
            let name = line[..<equals].trimmingCharacters(in: .whitespaces), key = section + name.lowercased()
            let value = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            if ["i.preup", "i.postup", "i.predown", "i.postdown"].contains(key) { throw .commands }
            guard Self.known.contains(key) else { throw .unsupported(String(name.prefix(40))) }
            if let old = values[key] {
                guard Self.lists.contains(key) else { throw peers > 1 ? .manyPeers : .notWireGuard }
                values[key] = old + "," + value
            } else { values[key] = value }
        }
        guard interfaces == 1 else { throw .notWireGuard }
        guard peers == 1 else { throw .manyPeers }
        func list(_ key: String) -> [String] {
            (values[key] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        }
        guard let privateKey = values["i.privatekey"], let publicKey = values["p.publickey"], Self.isKey(privateKey), Self.isKey(publicKey),
              values["p.presharedkey"].map(Self.isKey) ?? true else { throw .noKey }
        guard let address = list("i.address").lazy.compactMap({ Self.address($0) }).first else { throw .noAddress }
        let dns = list("i.dns").filter(Self.isIPv4)
        guard !dns.isEmpty else { throw .noDNS }
        guard list("p.allowedips").contains("0.0.0.0/0") else { throw .partial }
        let endpoint = (values["p.endpoint"] ?? "").split(separator: ":", omittingEmptySubsequences: false)
        guard endpoint.count == 2, let port = Self.number(endpoint[1], 1...65535), Self.isHost(String(endpoint[0])) else { throw .badEndpoint }
        if let mtu = values["i.mtu"], Self.number(mtu, 1280...1500) == nil { throw .badMTU }
        self.privateKey = privateKey
        self.publicKey = publicKey
        self.address = address
        self.dns = dns
        self.port = port
        host = String(endpoint[0])
        presharedKey = values["p.presharedkey"]
        mtu = values["i.mtu"]
    }

    public var name: ServerName? { label.flatMap(Self.name) }
    public var needsLookup: Bool { !Self.isIPv4(host) }

    /// То, что получит vpn-guard. nil, пока нет имени или адрес не превращён в IPv4.
    public var config: String? {
        guard let label, name != nil, !needsLookup else { return nil }
        return """
        [Interface]
        # \(label)
        PrivateKey = \(privateKey)
        Address = \(address)/32
        DNS = \(dns.joined(separator: ", "))
        \(mtu.map { "MTU = \($0)\n" } ?? "")[Peer]
        PublicKey = \(publicKey)
        \(presharedKey.map { "PresharedKey = \($0)\n" } ?? "")AllowedIPs = 0.0.0.0/0
        Endpoint = \(host):\(port)

        """
    }

    /// `# US-MA#301` -> `US-MA#301`.
    static func label(in line: some StringProtocol) -> String? {
        let line = line.trimmingCharacters(in: .whitespaces)
        guard line.hasPrefix("#") else { return nil }
        let label = line.dropFirst().trimmingCharacters(in: .whitespaces)
        return name(of: label) == nil ? nil : label
    }

    static func name(of label: String) -> ServerName? {
        guard label.wholeMatch(of: /[A-Z][A-Z](-[A-Z0-9]+)*#[0-9]+(-[A-Z0-9]+)*/.asciiOnlyDigits()) != nil else { return nil }
        return ServerName(label.replacingOccurrences(of: "#", with: "-"))
    }

    private static let lists: Set = ["i.address", "i.dns", "p.allowedips"]
    private static let known = lists.union(["i.privatekey", "i.mtu", "i.listenport", "p.publickey", "p.presharedkey", "p.endpoint", "p.persistentkeepalive"])

    private static func isKey(_ text: String) -> Bool { text.utf8.count == 44 && text.hasSuffix("=") && Data(base64Encoded: text).map { $0.count == 32 && $0.base64EncodedString() == text } ?? false }
    /// Int принял бы и «+5», а скрипт нет.
    private static func number(_ text: some StringProtocol, _ range: ClosedRange<Int>) -> Int? {
        guard text.utf8.allSatisfy({ (0x30...0x39).contains($0) }), let value = Int(text), range.contains(value) else { return nil }
        return value
    }
    /// `10.8.0.5/24` -> `10.8.0.5`. Маска не важна: весь интернет и так идёт в туннель, но испорченная значит, что испорчен и файл.
    private static func address(_ text: String) -> String? {
        let parts = text.split(separator: "/", omittingEmptySubsequences: false)
        guard isIPv4(String(parts[0])), parts.count == 1 || parts.count == 2 && number(parts[1], 0...32) != nil else { return nil }
        return String(parts[0])
    }
    public static func isIPv4(_ text: String) -> Bool {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy { (1...3).contains($0.utf8.count) && $0.utf8.allSatisfy { (0x30...0x39).contains($0) } && Int($0)! <= 255 }
    }
    private static func isHost(_ text: String) -> Bool {
        if isIPv4(text) { return true }
        // Последняя часть с буквой: иначе это испорченный IP.
        return text.utf8.count <= 253 && text.contains(".") && text.split(separator: ".").last?.contains(where: \.isLetter) == true
            && text.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x7A).contains($0 | 0x20) || $0 == 0x2D || $0 == 0x2E }
    }
}
