import Foundation

/// Всё, о чём приложение может попросить мост. Параметр есть только у use: имя сервера из списка, который составил root.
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

    /// Команда открывает сеть. Для неё мост требует пароль администратора.
    public var weakensProtection: Bool { self == .off }
    public var needsServer: Bool { self == .use }

    /// Сколько приложение ждёт ответа. Дольше, чем мост может работать в худшем случае: иначе приложение
    /// отключилось бы и этим прервало команду. За соотношением следит тест.
    public var timeout: TimeInterval {
        switch self {
        case .status, .journal: 40
        case .diagnostics: 70
        case .on, .use: 210
        case .off: 450
        case .proxyOn, .proxyOff: 180
        }
    }
}

/// Источник состояния: настоящий мост или демо.
public protocol GuardService: Sendable {
    /// `server` обязателен для use и недопустим для остальных команд.
    func send(_ command: GuardCommand, server: ServerName?) async throws -> BridgeResponse
}

extension GuardService {
    public func send(_ command: GuardCommand) async throws -> BridgeResponse { try await send(command, server: nil) }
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
