import Foundation

/// Заголовок запроса от программы: либо `CONNECT сайт:порт`, либо полный адрес `http://сайт/…`.
struct HTTPHead: Equatable {
    let method: String
    let host: String
    let port: UInt16
    /// Путь для обычного запроса, nil для CONNECT.
    let path: String?
    let version: String
    let fields: [String]
    /// Сколько байт тела идёт за заголовком. nil: заранее не известно.
    let bodyLength: Int?
    /// WebSocket без шифрования: после согласия сайта (код 101) по соединению идёт не HTTP.
    let isUpgrade: Bool

    init?(_ data: Data) {
        // Байты вне ASCII, NUL и одиночные переводы строк в заголовке - повод отказать, а не гадать.
        guard data.allSatisfy({ $0 < 0x80 && $0 != 0 }) else { return nil }
        let lines = String(decoding: data, as: UTF8.self).components(separatedBy: "\r\n")
        guard !lines.contains(where: { $0.utf8.contains(0x0A) || $0.utf8.contains(0x0D) }) else { return nil }
        let first = lines[0].split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        guard first.count == 3, ["HTTP/1.1", "HTTP/1.0"].contains(first[2]), !first[0].isEmpty,
              first[0].utf8.allSatisfy({ (0x41...0x5A).contains($0) }) else { return nil }
        method = first[0]
        version = first[2]
        fields = lines.dropFirst().filter { !$0.isEmpty }
        let target = first[1]
        let authority: Substring, usual: UInt16?
        if method == "CONNECT" {
            (authority, usual, path) = (Substring(target), nil, nil)
        } else {
            guard target.lowercased().hasPrefix("http://") else { return nil }
            let rest = target.dropFirst("http://".count)
            let end = rest.firstIndex { $0 == "/" || $0 == "?" } ?? rest.endIndex
            (authority, usual) = (rest[..<end], 80)
            path = rest[end...].hasPrefix("/") ? String(rest[end...]) : "/" + rest[end...]
        }
        // Другие переходы, например `h2c` у curl, просто не предлагаем сайту: он ответит обычной страницей.
        let isChunked = fields.contains { $0.lowercased().hasPrefix("transfer-encoding:") }
        let upgrades = fields.filter { $0.lowercased().hasPrefix("upgrade:") }.map { $0.dropFirst(8).trimmingCharacters(in: .whitespaces).lowercased() }
        isUpgrade = method != "CONNECT" && !isChunked && upgrades == ["websocket"]
        let lengths = fields.filter { $0.lowercased().hasPrefix("content-length:") }.map { $0.dropFirst(15).trimmingCharacters(in: .whitespaces) }
        if method == "CONNECT" || isChunked {
            bodyLength = nil
        } else if let length = lengths.first {
            guard Set(lengths).count == 1, length.utf8.allSatisfy({ (0x30...0x39).contains($0) }), let number = Int(length) else { return nil }
            bodyLength = number
        } else { bodyLength = 0 }
        guard let site = Self.split(authority, usual) else { return nil }
        (host, port) = site
    }

    private static func split(_ text: Substring, _ usual: UInt16?) -> (String, UInt16)? {
        var host = text, port = usual
        if text.hasPrefix("[") {
            guard let end = text.firstIndex(of: "]") else { return nil }
            host = text[text.index(after: text.startIndex)..<end]
            let tail = text[text.index(after: end)...]
            if !tail.isEmpty { guard tail.hasPrefix(":") else { return nil }; port = UInt16(tail.dropFirst()) }
            var address = in6_addr()
            guard inet_pton(AF_INET6, String(host), &address) == 1 else { return nil }
        } else {
            if let colon = text.lastIndex(of: ":") { host = text[..<colon]; port = UInt16(text[text.index(after: colon)...]) }
            guard host.utf8.allSatisfy({ byte in
                switch byte { case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2D, 0x2E, 0x5F: true; default: false }
            }) else { return nil }
        }
        guard (1...253).contains(host.utf8.count), let port, port > 0 else { return nil }
        return (String(host), port)
    }

    private var site: String { (host.contains(":") ? "[\(host)]" : host) + (port == 80 ? "" : ":\(port)") }

    /// Запрос для следующего узла. Одно соединение - один запрос: иначе вход пришлось бы добавлять в каждый следующий.
    /// `full` - с полным адресом, для HTTP-прокси. Через SOCKS5 запрос уходит уже самому сайту.
    func forwarded(full: Bool, authorization: String) -> Data {
        // Upgrade остаётся: иначе перестали бы работать WebSocket без шифрования.
        let dropped = ["proxy-authorization:", "proxy-connection:", "keep-alive:", "host:"] + (isUpgrade ? [] : ["connection:", "upgrade:", "http2-settings:"])
        let kept = fields.filter { field in !dropped.contains { field.lowercased().hasPrefix($0) } }
        let target = full ? "http://\(site)\(path ?? "/")" : path ?? "/"
        return Data(("\(method) \(target) \(version)\r\nHost: \(site)\r\n" + kept.map { $0 + "\r\n" }.joined()
            + (isUpgrade ? "" : "Connection: close\r\n") + (full ? authorization : "") + "\r\n").utf8)
    }

    /// Заголовок ответа с просьбой закрыть соединение: следующий запрос программа пришлёт по новому, и он уйдёт своему сайту.
    static func closing(_ head: Data) -> Data {
        // Latin-1 возвращает любые байты без изменений.
        guard let text = String(data: head, encoding: .isoLatin1) else { return head }
        let dropped = ["connection:", "proxy-connection:", "keep-alive:"]
        let lines = text.components(separatedBy: "\r\n").filter { line in !line.isEmpty && !dropped.contains { line.lowercased().hasPrefix($0) } }
        return (lines + ["Connection: close"]).joined(separator: "\r\n").appending("\r\n\r\n").data(using: .isoLatin1) ?? head
    }

    /// Код из первой строки ответа.
    static func status(_ head: Data) -> Int? {
        let line = String(decoding: head.prefix(64), as: UTF8.self).components(separatedBy: "\r\n")[0].split(separator: " ")
        guard line.count >= 2, line[0].hasPrefix("HTTP/1."), line[1].count == 3 else { return nil }
        return Int(line[1])
    }
}
