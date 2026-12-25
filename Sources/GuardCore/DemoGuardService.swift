import Foundation

/// Демо: состояние живёт в памяти, к системе не обращается.
/// Отдаёт текст в формате vpn-guard.sh, поэтому проходит через тот же разбор, что и настоящий.
public actor DemoGuardService: GuardService {
    public enum Scenario: String, CaseIterable, Sendable {
        case tunnel, closed, open, off, failed, unknown

        public var title: String {
            switch self {
            case .tunnel: "VPN работает"
            case .closed: "Интернет закрыт, VPN не отвечает"
            case .open: "Обычный интернет для family"
            case .off: "Защита выключена"
            case .failed: "Сбой защиты"
            case .unknown: "Мост не отвечает"
            }
        }
    }

    private var scenario: Scenario
    private var servers = ["NL-FREE-12", "JP-FREE-5", "US-MA-301", "US-CA-229"].compactMap { ServerName($0) }
    private var server = ServerName("US-MA-301")
    private let delay: Duration

    public init(scenario: Scenario = .tunnel, delay: Duration = .milliseconds(500)) {
        self.scenario = scenario
        self.delay = delay
    }

    public func select(_ scenario: Scenario) { self.scenario = scenario }

    public func send(_ command: GuardCommand, server chosen: ServerName? = nil) async throws -> BridgeResponse {
        if ![.status, .journal].contains(command) { try await Task.sleep(for: delay) }
        var exitCode: Int32 = 0
        let output: String
        switch command {
        case .status:
            guard scenario != .unknown else { throw GuardError.timedOut }
            output = statusText + serverText
            exitCode = scenario == .failed || scenario == .off ? 1 : 0
        case .journal: output = Self.journal
        case .diagnostics: output = Self.diagnostics
        case .on:
            select(.tunnel)
            output = "ДЕМО: защита включена"
        case .off:
            select(.off)
            output = "ДЕМО: защита выключена"
        case .proxyOn, .proxyOff: throw GuardError.rejected(.badRequest)
        case .use:
            guard let chosen, servers.contains(chosen) else { throw GuardError.rejected(.badRequest) }
            server = chosen
            output = "ДЕМО: выбран сервер \(chosen.text)"
        }
        return BridgeResponse(command: command, exitCode: exitCode, output: output)
    }

    private var serverText: String {
        "Сервер VPN: \(server?.text ?? "")\nМожно выбрать: \(servers.filter { $0 != server }.map(\.text).joined(separator: " "))\n"
    }

    private var statusText: String {
        let loaded = "Служба local.vpn-guard: загружена\nСлужба local.vpn-guard-watchdog: загружена\n"
        let checked = "Файрвол: включён, правила совпадают\nЗапрет проверен пробным пакетом 7 с назад\n"
        let onMac = "На экране: mac\nmac: ещё работает - loginwindow (412), Finder (640) и ещё 118\nБыстрое переключение: выключено\n"
        let onFamily = "На экране: family\nmac: вышел полностью\nБыстрое переключение: выключено\n"
        return switch scenario {
        case .tunnel: loaded + onMac + "Режим: tunnel (VPN через utun9), обновлён 1 с назад\n" + checked + "VPN: работает через utun9\n"
        case .closed: loaded + onMac + "Режим: closed (VPN не работает: сервер VPN ещё не ответил), обновлён 1 с назад\n" + checked
        case .open: loaded + onFamily + "Режим: open (обычный интернет для family), обновлён 1 с назад\n" + checked
        case .failed: loaded + onMac
            + "Режим: failed (пробный пакет к 192.0.2.1 прошёл сквозь запрет. Сеть закрыта запасным барьером), обновлён 2 с назад\n"
            + "ПЛОХО: файрвол выключен или правила другие\nПЛОХО: запрет давно не проверялся пробным пакетом\n"
            + "Запасной барьер: выключены сетевые службы: Wi-Fi;Ethernet;\n"
        case .off, .unknown:
            "ПЛОХО: служба local.vpn-guard НЕ загружена\nПЛОХО: служба local.vpn-guard-watchdog НЕ загружена\n"
            + onMac + "ПЛОХО: режим неизвестен, основная служба не работает\n"
        }
    }

    private static let journal = """
    ДЕМО: это пример, а не журнал этого Mac
    == /var/log/vpn-guard.log
    2026-01-01 09:00:00 Запуск
    2026-01-01 09:00:06 Запрет pf проверен, сетевые службы включены
    2026-01-01 09:00:06 Режим: closed. запуск
    2026-01-01 09:00:11 Режим: tunnel. VPN через utun9
    == /var/log/vpn-guard-watchdog.log
    2026-01-01 09:00:00 Основная служба не отвечает или ещё не запущена: закрываю сеть
    2026-01-01 09:00:07 Основная служба работает
    """

    private static let diagnostics = """
    ДЕМО: это пример, проверки на этом Mac не выполнялись
    ок    ключ закрыт
    ок    профили mac / family
    ок    конфиг WireGuard
    ок    синтаксис правил: closed
    ок    список сетевых служб читается
    """
}
