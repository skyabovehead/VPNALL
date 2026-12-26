import Foundation
import GuardCore

/// Всё, от чего зависит экран. Значение без побочных эффектов, поэтому правила показа проверяются тестами напрямую.
public struct GuardUIState: Equatable, Sendable {
    /// Более старые данные не показываются как текущие.
    public static let staleAfter: TimeInterval = 45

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
    /// Вариант профилей, о котором идёт вопрос или команда profiles.
    public private(set) var chosenProfiles: ProfileMode?
    /// Команда on оставляет защиту после пробного срока, а не включает её заново.
    private var keeping = false

    public init(installation: InstallationState, now: TimeInterval) {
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
        if let confirming, !isAvailable(confirming, chosen, chosenProfiles) { self.confirming = nil }
    }

    public mutating func refreshFailed(_ error: GuardError) { refreshError = error }

    public mutating func ask(_ command: GuardCommand, server: ServerName? = nil, profiles: ProfileMode? = nil) {
        guard isAvailable(command, server, profiles) else { return }
        actionError = nil
        chosen = server
        chosenProfiles = profiles
        confirming = command
    }

    public mutating func cancel() { confirming = nil }
    public mutating func dismissError() { actionError = nil }

    /// false, если действие недоступно или на него не ответили «да».
    public mutating func begin(_ command: GuardCommand) -> Bool {
        guard confirming == command, isAvailable(command, chosen, chosenProfiles) else { return false }
        keeping = command == .on && canKeep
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

    /// Команда не начата: мост занят другой, например добавлением сервера.
    public mutating func refuse(_ error: GuardError) {
        confirming = nil
        actionError = error
    }

    // MARK: - Что показать

    public var isStale: Bool {
        guard let statusAt, let status else { return true }
        // Служба подтверждает рабочий режим каждые пару секунд. Замолчала она - устарел и только что полученный ответ.
        let quiet = status.mode == .tunnel || status.mode == .open ? TimeInterval(status.modeAge ?? 0) : 0
        return now - statusAt + quiet > Self.staleAfter
    }

    public var indicator: GuardIndicator {
        guard running == nil, refreshError == nil, !isStale, let status else { return .unknown }
        return status.indicator
    }

    public var title: String {
        switch running {
        case .on: return keeping ? tr("Оставляю защиту…", "Keeping the protection…") : tr("Включаю защиту…", "Turning protection on…")
        case .off: return tr("Выключаю защиту…", "Turning protection off…")
        case .use: return tr("Меняю страну…", "Changing country…")
        case .profiles: return tr("Меняю профили…", "Changing accounts…")
        default: break
        }
        if refreshError == .guardNotInstalled { return tr("Защита не установлена", "Protection is not installed") }
        switch indicator {
        case .closed: return status?.mode == .tunnel ? tr("VPN работает", "VPN is working") : tr("Интернет закрыт", "Internet is blocked")
        case .open: return status?.switchedOff == true ? tr("Защита выключена", "Protection is off") : tr("Обычный интернет", "Normal internet")
        case .failed: return tr("Сбой защиты", "Protection failure")
        case .unknown: return isChecking ? tr("Проверяю…", "Checking…") : tr("Состояние неизвестно", "State unknown")
        }
    }

    public var subtitle: String {
        if let running {
            let text = switch running {
            case .off, .profiles: tr("macOS попросит пароль администратора.", "macOS will ask for an administrator password.")
            case .on where keeping: tr("Убираю пробный срок.", "Removing the trial limit.")
            case .use where status?.switchedOff == true:
                tr("Защита выключена, новая страна заработает после включения.", "Protection is off, the new country will be used once you turn it on.")
            case .use: tr("Интернета пока нет, защита не снимается.", "No internet for now, protection stays on.")
            default: tr("Интернет вернётся после проверки защиты.", "The internet returns once the protection is checked.")
            }
            // Долгая команда не должна выглядеть зависшей.
            let seconds = Int(now - (runningSince ?? now))
            return seconds < 5 ? text : tr("\(text) Прошло \(seconds) с, обычно до минуты.", "\(text) \(seconds) s so far, usually under a minute.")
        }
        switch indicator {
        case .closed:
            return status?.mode == .tunnel ? tr("Весь интернет идёт через VPN, прямой выход перекрыт.",
                        "All traffic goes through the VPN, direct access is blocked.") : closedReason
        case .open:
            if status?.switchedOff == true, status?.profilesUnfinished == true {
                return tr("Смена профилей не закончена. Сначала выбери вариант ещё раз, потом включай защиту.",
                          "The account change did not finish. Choose an option again first, then turn the protection on.")
            }
            return status?.switchedOff == true
                ? tr("Все профили выходят в интернет напрямую, без VPN.", "All accounts connect directly, without the VPN.")
                : tr("Профиль \(status?.consoleUser ?? "на экране") выходит напрямую. В профиле \(status?.guardedUser ?? "под защитой") снова включится VPN.",
                     "\(status?.consoleUser.map { "Account \($0)" } ?? "The current account") connects directly. The VPN turns on again for \(status?.guardedUser ?? "the protected account").")
        case .failed:
            if status?.blockRemains == true {
                return tr("Выключение не закончено, сайты могут не открываться. Выключи защиту ещё раз или включи её.",
                          "Turning off did not finish, websites may not open. Turn the protection off again, or turn it on.")
            }
            if needsProfiles, status?.otherProblems.isEmpty == true {
                // Пока служба не закрыла сеть, обещать закрытую нельзя.
                return status?.mode == .closed
                    ? tr("Смена профилей не закончена, интернет закрыт. Выбери вариант ещё раз.", "The account change did not finish and the internet is blocked. Choose an option again.")
                    : tr("Смена профилей не закончена. Выбери вариант ещё раз.", "The account change did not finish. Choose an option again.")
            }
            if let status, !status.detail.isEmpty { return status.detail.sentence }
            return tr("Служба работает не полностью, подробности ниже.", "The service is only partly working, see below.")
        case .unknown:
            if refreshError == .guardNotInstalled { return tr("VPNALL пока не следит за интернетом на этом Mac.", "VPNALL is not watching the internet on this Mac yet.") }
            if let refreshError { return refreshError.message }
            if isChecking { return tr("Спрашиваю службу, это пара секунд.", "Asking the service, this takes a few seconds.") }
            if isStale { return tr("Данные устарели, жду ответа.", "The data is out of date, waiting for an answer.") }
            return tr("Служба ответила, но подтверждений защиты не хватает.", "The service answered, but protection is not fully confirmed.")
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
        let other = switchableServers.isEmpty ? "" : tr(" Можно выбрать другую страну.", " You can choose another country.")
        switch detail {
        case "запуск", "поднимаю VPN": return tr("Подключаю VPN. Обычно это несколько секунд.",
                        "Connecting the VPN. This usually takes a few seconds.")
        case _ where isTrialOver: return tr("Пробный срок вышел. Оставь защиту, и интернет вернётся через VPN.",
                        "The trial is over. Keep the protection and the internet returns through the VPN.")
        case "жду Wi-Fi": return tr("Жду, пока подключится Wi\u{2011}Fi.", "Waiting for Wi\u{2011}Fi to connect.")
        case "жду повтора VPN": return tr("Жду VPN, скоро попробую снова.", "Waiting for the VPN, will try again soon.") + other
        case let text where text.hasPrefix("VPN не работает: сервер VPN "): return tr("Сервер VPN не отвечает, пробую снова.",
                        "The VPN server is not answering, trying again.") + other
        case "включено быстрое переключение пользователей":
            return tr("Включено быстрое переключение пользователей. Как это исправить: «Настройки» > «Профили».",
                      "Fast user switching is on. How to fix it: Settings > Accounts.")
        case let text where text.hasPrefix("закрываю фоновые службы ") || text.hasPrefix("проверяю, что "):
            return tr("Закрываю программы профиля \(status?.guardedUser ?? ""). Интернет откроется обычно меньше чем через минуту.",
                      "Closing what account \(status?.guardedUser ?? "") left running. The internet usually opens in under a minute.")
        case let text where text.contains(" вышел, но ещё работают: "):
            // Повторный выход такую программу не закроет.
            let left = text.split(separator: ": ", maxSplits: 1).last.map(String.init) ?? ""
            let main = status?.guardedUser ?? "", here = status?.consoleUser ?? ""
            return tr("Профиль \(main) закрыт, но его программа ещё работает: \(left). Перезагрузи Mac и сразу войди в \(here).",
                      "Account \(main) is logged out, but its program is still running: \(left). Restart the Mac and log in to \(here) first.")
        case _ where detail == "настройка профилей не завершена, повтори profiles" || detail.hasPrefix("профиля ") && detail.hasSuffix(" нет в macOS"):
            return ScriptText.message(detail).capitalizedFirst.replacing(tr(", повтори profiles", ", repeat profiles"), with: "")
                + tr(". Открой «Настройки» > «Профили» и выбери вариант ещё раз.", ". Open Settings > Accounts and choose again.")
        case let text where text.hasPrefix("фоновые службы ") && text.contains(" не закрываются: "):
            // Первым после перезагрузки входит профиль с обычным интернетом: у закрытого тогда не будет ни одной программы.
            let main = status?.guardedUser ?? "", second = status?.secondUser.flatMap { $0.isEmpty ? nil : $0 } ?? status?.consoleUser ?? ""
            return tr("Фоновые службы профиля \(main) не закрываются. Перезагрузи Mac и сразу войди в \(second), а не в \(main).",
                      "Background services of account \(main) do not close. Restart the Mac and log in to \(second) first, not to \(main).")
        case let text where text.contains(" ещё работает: "):
            let user = status?.guardedUser ?? ""
            return tr("Профиль \(user) ещё открыт. Вернись в него и выбери «Завершить сеанс» в меню Apple.",
                      "Account \(user) is still open. Go back to it and choose Log Out in the Apple menu.")
        default: return detail.sentence
        }
    }

    /// Насколько свежи данные. Точные секунды - только когда пора насторожиться.
    public var freshness: String? {
        guard running == nil, let statusAt else { return nil }
        let age = max(0, Int(now - statusAt))
        return age < 20 ? tr("Проверено только что", "Checked just now") : tr("Проверено \(age) с назад", "Checked \(age) s ago")
    }

    /// Почему пункт паузы неактивен.
    public static var pauseUnavailable: String {
        tr("Недоступно до реализации безопасной паузы в vpn-guard.", "Not available until vpn-guard has a safe pause.")
    }

    // MARK: - Что можно нажать

    private var canAct: Bool { running == nil && installation == .ready }
    /// Идёт или вышел пробный срок, и защита исправна: её можно оставить насовсем той же командой on.
    public var canKeep: Bool {
        guard canAct, refreshError == nil, !isStale, let status else { return false }
        return status.trial != nil && status.guardRunning && indicator != .failed
    }
    var isTrialOver: Bool { status?.detail.hasPrefix("пробный срок вышел") == true }
    public var canTurnOn: Bool {
        guard canAct else { return false }
        // Мост есть, но статус не прочитался: включить защиту можно и вслепую, хуже от этого не станет.
        guard let status, refreshError == nil else { return refreshError != nil }
        return !status.guardRunning || indicator == .failed || canKeep
    }
    /// Доступно и после оборванного off: службы уже выгружены, но сеть ещё закрыта или защита вернётся.
    public var canTurnOff: Bool {
        guard canAct, let status else { return false }
        return status.guardRunning || !status.disabledServices.isEmpty || status.returnsAfterReboot || status.blockRemains
    }
    /// Кому какой интернет доступен, можно утверждать только при исправной защите и свежем ответе. Иначе говорим то же, что на панели.
    var isAccessKnown: Bool {
        switch look {
        case .vpn, .open: true
        case .failed: needsProfiles && status?.otherProblems.isEmpty == true
        case .blocked, .unknown, .working: false
        }
    }
    /// Помочь может только вкладка «Профили»: туда и ведёт кнопка на панели.
    /// После оборванного off сначала нужно закончить его: запрет снимает он, а не выбор профилей.
    public var needsProfiles: Bool { canChangeProfiles && status?.profilesUnfinished == true && status?.blockRemains == false }

    /// Другие серверы из списка root. Пусто, если сменить сервер сейчас нельзя.
    public var switchableServers: [ServerName] {
        guard canAct, refreshError == nil, let status,
              // Нынешнему файлу без имени его даёт сама команда use, но только у новой защиты.
              status.server != nil || status.profileMode != nil else { return [] }
        return status.otherServers.sorted { ($0.place, $0.text) < ($1.place, $1.text) }
    }

    /// Выбрать нынешний сервер ещё раз, чтобы заработал его новый файл.
    public var canApplyNewFile: Bool { canAct && refreshError == nil && status?.server != nil && status?.hasNewFile == true }

    /// Можно ли сменить вариант профилей. Старая защита о вариантах не говорит и менять их не умеет.
    /// Когда работает только одна из двух служб, скрипт откажет: сначала нужно включить обе.
    public var canChangeProfiles: Bool {
        canAct && refreshError == nil && !isStale && status?.profileMode != nil && status?.mainLoaded == status?.watchdogLoaded
    }
    /// Прошлую смену нужно довести до конца, даже если выбран тот же вариант.
    private func canApply(_ mode: ProfileMode?) -> Bool {
        guard canChangeProfiles, let mode, mode.isValid, let status else { return false }
        return mode != status.profileMode || status.profilesUnfinished
    }

    private func isAvailable(_ command: GuardCommand, _ server: ServerName?, _ profiles: ProfileMode?) -> Bool {
        switch command {
        case .on: canTurnOn
        case .off: canTurnOff
        case .use: server.map { switchableServers.contains($0) || canApplyNewFile && $0 == status?.server } ?? false
        case .status, .journal, .diagnostics, .proxyOn, .proxyOff, .addServer, .removeServer: false
        case .profiles: canApply(profiles)
        }
    }
}

extension String {
    /// Причины в vpn-guard.sh пишутся со строчной буквы и без точки.
    fileprivate var sentence: String {
        let text = ScriptText.message(self)
        return text.isEmpty ? "" : (text.hasPrefix("pf ") ? tr("Файрвол \(text)",
                        "The \(text.replacing("pf ", with: "pf firewall ", maxReplacements: 1))") : text.capitalizedFirst) + (text.hasSuffix(".") ? "" : ".")
    }
}
