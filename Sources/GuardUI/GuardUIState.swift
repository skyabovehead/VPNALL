import Foundation
import GuardCore

public enum GuardSource: Equatable, Sendable { case demo, live }

/// Всё, от чего зависит экран. Значение без побочных эффектов, поэтому правила показа проверяются тестами напрямую.
public struct GuardUIState: Equatable, Sendable {
    /// Более старые данные не показываются как текущие.
    public static let staleAfter: TimeInterval = 45

    public var source: GuardSource
    public var installation: InstallationState
    public var now: TimeInterval
    public private(set) var status: GuardStatus?
    public private(set) var statusAt: TimeInterval?
    public private(set) var refreshError: GuardError?
    public private(set) var actionError: GuardError?
    public private(set) var running: GuardCommand?
    private var runningSince: TimeInterval?
    /// Последний известный сервер. Показывается приглушённо, пока идёт проверка, чтобы панель не прыгала.
    private var lastServer: ServerName?
    /// on, off или use, пока приложение ждёт ответа на «Включить?», «Выключить?» или «Сменить?».
    public private(set) var confirming: GuardCommand?
    /// Сервер, о котором идёт вопрос или команда use.
    public private(set) var chosen: ServerName?

    public init(source: GuardSource, installation: InstallationState, now: TimeInterval) {
        self.source = source
        self.installation = installation
        self.now = now
    }

    // MARK: - События

    public mutating func refreshed(_ response: BridgeResponse, at time: TimeInterval) {
        now = max(now, time)
        status = GuardStatus(parsing: response.output, exitCode: response.exitCode ?? -1)
        statusAt = time
        lastServer = status?.server
        refreshError = nil
        // Состояние успело измениться, и вопрос потерял смысл.
        if let confirming, !isAvailable(confirming, chosen) { self.confirming = nil }
    }

    public mutating func refreshFailed(_ error: GuardError) { refreshError = error }

    public mutating func ask(_ command: GuardCommand, server: ServerName? = nil) {
        guard isAvailable(command, server) else { return }
        actionError = nil
        chosen = server
        confirming = command
    }

    public mutating func cancel() { confirming = nil }
    public mutating func dismissError() { actionError = nil }

    /// false, если действие недоступно или на него не ответили «да».
    public mutating func begin(_ command: GuardCommand) -> Bool {
        guard confirming == command, isAvailable(command, chosen) else { return false }
        running = command
        runningSince = now
        confirming = nil
        actionError = nil
        return true
    }

    /// Прежний статус больше не описывает Mac: до новой проверки состояние неизвестно.
    public mutating func finished(_ result: Result<BridgeResponse, GuardError>, at time: TimeInterval) {
        now = max(now, time)
        running = nil
        status = nil
        statusAt = nil
        if case .failure(let error) = result { actionError = error }
        else if chosen != nil { lastServer = chosen }
    }

    // MARK: - Что показать

    public var isStale: Bool { statusAt.map { now - $0 > Self.staleAfter } ?? true }

    public var indicator: GuardIndicator {
        guard running == nil, refreshError == nil, !isStale, let status else { return .unknown }
        return status.indicator
    }

    public var title: String {
        switch running {
        case .on: return "Включаю защиту…"
        case .off: return "Выключаю защиту…"
        case .use: return "Меняю страну…"
        default: break
        }
        switch indicator {
        case .closed: return status?.mode == .tunnel ? "VPN работает" : "Интернет закрыт"
        case .open: return status?.switchedOff == true ? "Защита выключена" : "Обычный интернет"
        case .failed: return "Сбой защиты"
        case .unknown: return isChecking ? "Проверяю…" : "Состояние неизвестно"
        }
    }

    public var subtitle: String {
        if let running {
            if source == .demo { return "Демо: команда не выполняется." }
            let text = switch running {
            case .off: "macOS попросит пароль администратора."
            case .use: "Интернета пока нет, защита не снимается."
            default: "Интернет вернётся после проверки защиты."
            }
            // Долгая команда не должна выглядеть зависшей.
            let seconds = Int(now - (runningSince ?? now))
            return seconds < 5 ? text : "\(text) Прошло \(seconds) с, обычно до минуты."
        }
        switch indicator {
        case .closed:
            return status?.mode == .tunnel ? "Весь интернет идёт через VPN, прямой выход перекрыт." : closedReason
        case .open:
            return status?.switchedOff == true
                ? "Все профили выходят в интернет напрямую, без VPN."
                : "Профиль \(status?.consoleUser ?? "на экране") выходит напрямую. В профиле \(status?.guardedUser ?? "под защитой") снова включится VPN."
        case .failed:
            if let status, !status.detail.isEmpty { return status.detail.sentence }
            return "Служба работает не полностью, подробности ниже."
        case .unknown:
            if let refreshError { return refreshError.message }
            if isChecking { return "Спрашиваю службу, это пара секунд." }
            if isStale { return "Данные устарели, жду ответа." }
            return "Служба ответила, но подтверждений защиты не хватает."
        }
    }

    /// Первого ответа ещё нет: сразу после запуска или после действия.
    public var isChecking: Bool { running == nil && status == nil && refreshError == nil }

    /// Что показать в карточке страны: пока страна меняется, ту, на которую переключаемся.
    public var shownServer: ServerName? {
        if running == .use { return chosen }
        if running != nil || isChecking { return status?.server ?? lastServer }
        return refreshError == nil ? status?.server : nil
    }

    /// Почему закрыто, словами для человека. Незнакомая причина показывается как есть.
    private var closedReason: String {
        let detail = status?.detail ?? ""
        let other = switchableServers.isEmpty ? "" : " Можно выбрать другую страну."
        switch detail {
        case "запуск", "поднимаю VPN": return "Подключаю VPN. Обычно это несколько секунд."
        case "жду Wi-Fi": return "Жду, пока подключится Wi\u{2011}Fi."
        case "жду повтора VPN": return "Жду VPN, скоро попробую снова." + other
        case let text where text.hasPrefix("VPN не работает: сервер VPN "): return "Сервер VPN не отвечает, пробую снова." + other
        default: return detail.sentence
        }
    }

    /// Насколько свежи данные. Точные секунды - только когда пора насторожиться.
    public var freshness: String? {
        guard running == nil, let statusAt else { return nil }
        let age = max(0, Int(now - statusAt))
        return age < 20 ? "Проверено только что" : "Проверено \(age) с назад"
    }

    /// Текст рядом со значком в строке меню. В демо пометка обязательна: иначе замок выглядел бы настоящей защитой.
    public var menuBarText: String { source == .demo ? "Демо" : "" }

    /// Одинаково в рабочем режиме и в демо: демо не должно обещать того, чего нет.
    public static let pauseUnavailable = "Недоступно до реализации безопасной паузы в vpn-guard."

    /// Постоянная пометка демо. В рабочем режиме то же самое говорят состояние и подсказка к ошибке.
    public var banner: String? {
        guard source == .demo else { return nil }
        return switch installation {
        case .notInstalled:
            "Демо: на этом Mac ничего не меняется. Для настоящей защиты требуется установка."
        case .bridgeMissing: "Демо: на этом Mac ничего не меняется. Для управления защитой нужен мост."
        case .ready: "Демо: на этом Mac ничего не меняется, состояние ненастоящее."
        }
    }

    // MARK: - Что можно нажать

    private var canAct: Bool { running == nil && (source == .demo || installation == .ready) }
    public var canTurnOn: Bool {
        guard canAct else { return false }
        // Мост есть, но статус не прочитался: включить защиту можно и вслепую, хуже от этого не станет.
        guard let status, refreshError == nil else { return refreshError != nil }
        return !status.guardRunning || indicator == .failed
    }
    /// Доступно и после оборванного off: службы уже выгружены, но сеть ещё закрыта или защита вернётся.
    public var canTurnOff: Bool {
        guard canAct, let status else { return false }
        return status.guardRunning || !status.disabledServices.isEmpty || status.returnsAfterReboot
    }

    /// Другие серверы из списка root. Пусто, если сменить сервер сейчас нельзя.
    public var switchableServers: [ServerName] {
        guard canAct, refreshError == nil, let status, status.server != nil else { return [] }
        return status.otherServers.sorted { ($0.place, $0.text) < ($1.place, $1.text) }
    }

    private func isAvailable(_ command: GuardCommand, _ server: ServerName?) -> Bool {
        switch command {
        case .on: canTurnOn
        case .off: canTurnOff
        case .use: server.map(switchableServers.contains) ?? false
        case .status, .journal, .diagnostics, .proxyOn, .proxyOff: false
        }
    }
}

extension String {
    /// Причины в vpn-guard.sh пишутся со строчной буквы и без точки.
    fileprivate var sentence: String {
        isEmpty ? "" : (hasPrefix("pf ") ? "Файрвол \(self)" : capitalizedFirst) + (hasSuffix(".") ? "" : ".")
    }
}
