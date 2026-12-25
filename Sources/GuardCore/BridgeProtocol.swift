import Foundation

public enum BridgeProtocol {
    public static let version = 1
    public static let socketPath = "/var/run/vpnall/bridge.sock"
    /// Право macOS, которое мост проверяет перед off.
    public static let rightName = "local.vpnall.weaken-protection"
    public static let authorizationBytes = 32
    public static let maxRequestBytes = 128
    public static let maxResponseBytes = 1 << 20
}

/// Запрос: одна строка ASCII `VPNALL/1 <команда>[ <64 hex> | <сервер>]\n`.
/// Формат нарочно беднее JSON: процессу root почти нечего разбирать.
public struct BridgeRequest: Equatable, Sendable {
    public let command: GuardCommand
    /// Внешняя форма AuthorizationRef. Это не пароль: приложение пароль не видит.
    public let authorization: Data?
    public let server: ServerName?

    /// nil, если билет или сервер есть у команды, которой он не нужен, или его нет там, где он обязателен.
    public init?(command: GuardCommand, authorization: Data? = nil, server: ServerName? = nil) {
        guard command.weakensProtection == (authorization != nil), command.needsServer == (server != nil) else { return nil }
        if let authorization, authorization.count != BridgeProtocol.authorizationBytes { return nil }
        self.command = command
        self.authorization = authorization
        self.server = server
    }

    public func encoded() -> Data {
        var line = "VPNALL/\(BridgeProtocol.version) \(command.rawValue)"
        if let authorization { line += " " + authorization.map { String(format: "%02x", $0) }.joined() }
        if let server { line += " " + server.text }
        return Data((line + "\n").utf8)
    }

    /// Принимает только точное совпадение. Лишний пробел, регистр, хвост после команды - отказ.
    public static func decode(_ data: Data) -> BridgeRequest? {
        guard data.count <= BridgeProtocol.maxRequestBytes, data.last == 0x0A,
              data.dropLast().allSatisfy({ (0x20...0x7E).contains($0) }) else { return nil }
        let parts = String(decoding: data.dropLast(), as: UTF8.self)
            .split(separator: " ", omittingEmptySubsequences: false)
        guard (2...3).contains(parts.count), parts[0] == "VPNALL/\(BridgeProtocol.version)",
              let command = GuardCommand(rawValue: String(parts[1])) else { return nil }
        guard parts.count == 3 else { return BridgeRequest(command: command) }
        if command.needsServer { return ServerName(parts[2]).flatMap { BridgeRequest(command: command, server: $0) } }
        guard let token = hexData(parts[2]) else { return nil }
        return BridgeRequest(command: command, authorization: token)
    }

    private static func hexData(_ text: Substring) -> Data? {
        let digits = text.utf8.map { byte -> UInt8? in
            switch byte {
            case 0x30...0x39: byte - 0x30
            case 0x61...0x66: byte - 0x61 + 10
            default: nil
            }
        }
        guard digits.count == BridgeProtocol.authorizationBytes * 2, !digits.contains(nil) else { return nil }
        let values = digits.compactMap { $0 }
        return Data(stride(from: 0, to: values.count, by: 2).map { values[$0] << 4 | values[$0 + 1] })
    }
}

/// Почему мост отказал, не дойдя до результата команды.
public enum BridgeFailure: String, Codable, Sendable, CaseIterable {
    case badRequest, notAuthorized, rightMissing, busy, guardMissing, guardUnsafe, timedOut, internalError
    /// Клиент отключился или мост завершается. status остановлен, on и off не запускались.
    case cancelled
    /// Команда закончилась без ошибки, но status не подтвердил результат.
    case unconfirmed
    /// Процесс команды не удалось завершить.
    case helperStuck
    /// Пароль ввели слишком поздно, команда не запускалась.
    case authorizationExpired
    /// on или off не уложились в срок. Их не прерывают: они закончат сами, до этого мост отвечает `busy`.
    case stillRunning
    /// Пока было открыто окно пароля, кто-то выполнил другую команду. Согласие относилось к прежнему состоянию.
    case stateChanged
}

/// Ответ: один объект JSON до конца потока.
public struct BridgeResponse: Codable, Equatable, Sendable {
    public var version: Int
    public var command: GuardCommand?
    /// Код vpn-guard.sh; nil, если скрипт не запускался.
    public var exitCode: Int32?
    public var output: String
    public var failure: BridgeFailure?

    public init(command: GuardCommand?, exitCode: Int32? = nil, output: String = "", failure: BridgeFailure? = nil) {
        self.version = BridgeProtocol.version
        self.command = command
        self.exitCode = exitCode
        self.output = output
        self.failure = failure
    }

    /// Разбирает ответ и превращает отказ в ошибку. Ненулевой код status и diagnostics - это данные, а не сбой.
    public static func decode(_ data: Data, for command: GuardCommand) throws -> BridgeResponse {
        struct Header: Decodable { let version: Int }
        guard let header = try? JSONDecoder().decode(Header.self, from: data) else { throw GuardError.malformedResponse }
        guard header.version == BridgeProtocol.version else { throw GuardError.versionMismatch(header.version) }
        guard let response = try? JSONDecoder().decode(BridgeResponse.self, from: data) else { throw GuardError.malformedResponse }
        return try response.checked(for: command)
    }

    public func checked(for expected: GuardCommand) throws -> BridgeResponse {
        if let failure { throw GuardError.rejected(failure) }
        guard command == expected else { throw GuardError.malformedResponse }
        switch expected {
        case .status, .diagnostics:
            guard exitCode != nil else { throw GuardError.malformedResponse }
        case .journal: break
        case .on, .off, .use, .proxyOn, .proxyOff:
            guard let exitCode else { throw GuardError.malformedResponse }
            guard exitCode == 0 else { throw GuardError.commandFailed(expected, output: output) }
        }
        return self
    }
}
