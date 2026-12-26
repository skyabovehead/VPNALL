import Foundation

/// Всё, о чём приложение может попросить мост.
///
/// Паузы здесь намеренно нет: из готовых команд vpn-guard.sh её можно собрать только через off,
/// а он открывает сеть всем профилям.
public enum GuardCommand: String, CaseIterable, Codable, Sendable {
    case status, journal, diagnostics, on, off
    /// Выбрать сервер VPN. Защиту не снимает, поэтому пароля не требует.
    case use
    /// Направить программы к посреднику приложения или вернуть как было. Адрес и пароль прокси мосту не передаются.
    /// Весь трафик по-прежнему идёт через VPN, поэтому пароля администратора эти команды не требуют.
    case proxyOn = "proxy-on", proxyOff = "proxy-off"
    /// Добавить файлы WireGuard в список серверов. Через новый сервер мог бы пойти весь интернет, поэтому нужен пароль администратора.
    case addServer = "add-server"
    /// Убрать сервер из списка. Нынешний сервер скрипт не удаляет, сети это не касается.
    case removeServer = "remove-server"
    /// Выбор профилей может открыть обычный интернет второму профилю.
    case profiles

    /// Команда может открыть прямой выход в сеть.
    public var weakensProtection: Bool { self == .off || self == .profiles }
    /// Мост требует пароль администратора.
    public var needsPassword: Bool { weakensProtection || self == .addServer }
    public var needsServer: Bool { self == .use || self == .removeServer }
    public var needsConfig: Bool { self == .addServer }
    public var needsProfiles: Bool { self == .profiles }

    /// Сколько приложение ждёт ответа. Дольше, чем мост может работать в худшем случае: иначе приложение
    /// отключилось бы и этим прервало команду. За соотношением следит тест.
    public var timeout: TimeInterval {
        switch self {
        case .status, .journal: 40
        case .diagnostics: 70
        case .on, .use: 210
        case .off: 450
        case .proxyOn, .proxyOff: 180
        case .addServer: 220
        case .removeServer: 90
        case .profiles: 330
        }
    }
}

/// Источник состояния: мост, а в тестах подставная служба.
public protocol GuardService: Sendable {
    /// `server` обязателен для use и removeServer, `config` для addServer, `profileMode` для profiles.
    func send(_ command: GuardCommand, server: ServerName?, config: Data?, profileMode: ProfileMode?) async throws -> BridgeResponse
}

extension GuardService {
    public func send(_ command: GuardCommand, server: ServerName? = nil, config: Data? = nil) async throws -> BridgeResponse {
        try await send(command, server: server, config: config, profileMode: nil)
    }

    public func send(_ command: GuardCommand, profileMode: ProfileMode) async throws -> BridgeResponse {
        try await send(command, server: nil, config: nil, profileMode: profileMode)
    }
}

public enum MonotonicClock {
    /// Секунды, которые во сне Mac стоят. По ним идут сроки команд и соединений: закрытая крышка не должна
    /// превращать исправную команду в зависшую.
    public static func uptime() -> TimeInterval {
        TimeInterval(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1_000_000_000
    }

    /// Секунды, которые идут и во сне Mac и не зависят от перевода часов. Для возраста данных и срока пароля.
    public static func now() -> TimeInterval {
        TimeInterval(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1_000_000_000
    }
}
