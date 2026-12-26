import AppKit
import GuardCore
import Testing
@testable import GuardUI

let healthy = "Служба local.vpn-guard: загружена\nСлужба local.vpn-guard-watchdog: загружена\nНа экране: mac\n"
let checks = "Файрвол: включён, правила совпадают\nЗапрет проверен пробным пакетом 7 с назад\n"
let tunnelText = healthy + "Режим: tunnel (VPN через utun9), обновлён 1 с назад\n" + checks + "VPN: работает через utun9\n"
let openText = healthy + "Режим: open (обычный интернет для family), обновлён 1 с назад\n" + checks
let failedText = healthy + "Режим: failed (pf не включается), обновлён 1 с назад\nПЛОХО: файрвол выключен или правила другие\n"
let offText = "ПЛОХО: служба local.vpn-guard НЕ загружена\nПЛОХО: служба local.vpn-guard-watchdog НЕ загружена\nПЛОХО: режим неизвестен, основная служба не работает\n"

let trialOverText = tunnelText.replacingOccurrences(of: "tunnel (VPN через utun9)", with: "closed (пробный срок вышел: on - оставить защиту, off - снять)")
    + "Пробный срок вышел: у mac сеть закрыта. on - оставить защиту, off - снять\n"

func statusResponse(_ text: String, code: Int32 = 0) -> BridgeResponse {
    BridgeResponse(command: .status, exitCode: code, output: text)
}

@Suite struct GuardUIStateTests {
    private func state(_ response: BridgeResponse? = nil, installation: InstallationState = .ready) -> GuardUIState {
        var ui = GuardUIState(installation: installation, now: 100)
        if let response { ui.refreshed(response, at: 100) }
        return ui
    }

    @Test func fourStates() {
        let cases: [(GuardUIState, GuardIndicator, String)] = [
            (state(statusResponse(tunnelText)), .closed, "VPN работает"),
            (state(statusResponse(openText)), .open, "Обычный интернет"),
            (state(statusResponse(offText, code: 1)), .open, "Защита выключена"),
            (state(statusResponse(failedText, code: 1)), .failed, "Сбой защиты"),
            (state(), .unknown, "Проверяю…"),
        ]
        for (ui, indicator, title) in cases {
            #expect(ui.indicator == indicator)
            #expect(ui.title == title)
            #expect(!ui.subtitle.isEmpty)
        }
    }

    /// Замок с работающим VPN и без интернета - разные вещи, и оба не похожи на сбой.
    @Test func looks() {
        let closed = tunnelText.replacingOccurrences(of: "tunnel (VPN через utun9)", with: "closed (жду Wi-Fi)")
        #expect(state(statusResponse(tunnelText)).look == .vpn)
        #expect(state(statusResponse(closed)).look == .blocked)
        #expect(state(statusResponse(closed)).subtitle.hasPrefix("Жду, пока подключится"))
        #expect(state(statusResponse(openText)).look == .open && state(statusResponse(failedText, code: 1)).look == .failed)
        var ui = state()
        #expect(ui.look == .working && ui.isChecking)
        ui.refreshFailed(.timedOut)
        #expect(ui.look == .unknown && ui.title == "Состояние неизвестно")
    }

    /// Домашний профиль без интернета: панель говорит, что сделать, а не перечисляет процессы.
    @Test func closedSecondAccountSaysWhatToDo() {
        func subtitle(_ detail: String) -> String {
            let text = tunnelText.replacingOccurrences(of: "tunnel (VPN через utun9)", with: "closed (\(detail))").replacingOccurrences(of: "На экране: mac", with: "На экране: family")
            return state(statusResponse("Профиль с VPN: mac\nВторой профиль: family\n" + text)).subtitle
        }
        #expect(subtitle("mac ещё работает: Finder (640)") == "Профиль mac ещё открыт. Вернись в него и выбери «Завершить сеанс» в меню Apple.")
        #expect(subtitle("закрываю фоновые службы mac") == "Закрываю программы профиля mac. Интернет откроется обычно меньше чем через минуту.")
        #expect(subtitle("mac вышел, но ещё работают: tmux (923)") == "Профиль mac закрыт, но его программа ещё работает: tmux (923). Перезагрузи Mac и сразу войди в mac.".replacingOccurrences(of: "войди в mac", with: "войди в family"))
        #expect(subtitle("фоновые службы mac не закрываются: cfprefsd (920)").hasSuffix("Перезагрузи Mac и сразу войди в family, а не в mac."))
        #expect(subtitle("проверяю, что mac вышел полностью").hasPrefix("Закрываю программы профиля mac"))
        #expect(subtitle("включено быстрое переключение пользователей").contains("«Профили»"))
    }

    /// Когда VPN не поднимается, панель говорит почему и советует другую страну, только если она есть.
    @Test func closedReasons() {
        func subtitle(_ detail: String, _ servers: String = "Сервер VPN: NL-1\nМожно выбрать: US-CA-2\n") -> String {
            state(statusResponse(tunnelText.replacingOccurrences(of: "tunnel (VPN через utun9)", with: "closed (\(detail))") + servers)).subtitle
        }
        for detail in ["запуск", "поднимаю VPN"] { #expect(subtitle(detail).hasPrefix("Подключаю VPN.")) }
        for detail in ["VPN не работает: сервер VPN ещё не ответил", "VPN не работает: сервер VPN молчит 190 с"] {
            #expect(subtitle(detail) == "Сервер VPN не отвечает, пробую снова. Можно выбрать другую страну.")
            #expect(subtitle(detail, "Сервер VPN: NL-1\n") == "Сервер VPN не отвечает, пробую снова.")
        }
        #expect(subtitle("жду повтора VPN").contains("другую страну"))
        #expect(subtitle("VPN не работает: нет туннеля").contains("нет туннеля"))
    }

    /// Здоровая защита ничего лишнего не показывает, а каждая неисправность и предупреждение видны.
    @Test func notesShowOnlyWhatMatters() {
        #expect(state(statusResponse(tunnelText)).notes.isEmpty)
        #expect(state(statusResponse(offText, code: 1)).notes.isEmpty)
        let neighbour = "Сервер VPN: NL-1\nМожно выбрать: US-CA-2\nВНИМАНИЕ: быстрое переключение включено, у family сети не будет\n"
        #expect(state(statusResponse(offText + neighbour, code: 1)).notes.isEmpty)
        #expect(state(statusResponse(tunnelText + neighbour)).notes.map(\.kind) == [.hint])
        #expect(state(statusResponse(failedText, code: 1)).notes == [GuardNote(kind: .problem, text: "Файрвол выключен или правила другие")])
        let text = openText + "ВНИМАНИЕ: внимание\nmac: ещё работает - Finder (640)\nЗапасной барьер: выключены сетевые службы: Wi-Fi;\nПробный режим до: завтра\nСервер VPN: NL-1\n"
        let kinds = state(statusResponse(text.replacingOccurrences(of: "На экране: mac", with: "На экране: family"))).notes.map(\.kind)
        #expect(kinds == [.barrier, .session, .warning, .trial, .hint])
        var ui = state(statusResponse(failedText, code: 1))
        ui.refreshFailed(.bridgeNotInstalled)
        #expect(ui.notes.map(\.kind) == [.hint])
        #expect(ui.notes.first?.command == "sudo bash '/Library/Application Support/vpn-guard/vpn-guard.sh' status")
        // Для защищённого профиля быстрое переключение - сведение, для соседнего - причина, почему нет сети.
        let switching = "mac: ещё работает - Finder (640)\nВНИМАНИЕ: быстрое переключение включено, у family сети не будет\n"
        #expect(state(statusResponse(tunnelText + neighbour)).notes.map(\.kind) == [.hint])
        let other = tunnelText.replacingOccurrences(of: "На экране: mac", with: "На экране: family") + switching
        #expect(state(statusResponse(other)).notes.map(\.kind) == [.session, .warning])
    }

    /// Во время смены страны и проверки после неё карточка страны остаётся на месте.
    @Test func serverStaysVisibleDuringSwitch() throws {
        let nl = try #require(ServerName("NL-12")), us = try #require(ServerName("US-MA-301"))
        var ui = state(statusResponse(tunnelText + "Сервер VPN: US-MA-301\nМожно выбрать: NL-12\n"))
        #expect(ui.shownServer == us)
        ui.ask(.use, server: nl)
        _ = ui.begin(.use)
        #expect(ui.shownServer == nl)
        var failed = ui
        ui.finished(.success(BridgeResponse(command: .use, exitCode: 0)), at: 110)
        #expect(ui.isChecking && ui.shownServer == nl)
        // Не вышло: новую страну не обещаем.
        failed.finished(.failure(.rejected(.unconfirmed)), at: 110)
        #expect(failed.shownServer == us)
        failed.refreshFailed(.timedOut)
        #expect(failed.shownServer == nil)
    }

    @Test func freshnessAndElapsedTime() {
        var ui = state(statusResponse(tunnelText))
        #expect(ui.freshness == "Проверено только что")
        ui.now = 130
        #expect(ui.freshness == "Проверено 30 с назад")
        ui.ask(.off)
        _ = ui.begin(.off)
        #expect(ui.freshness == nil && !ui.subtitle.contains("Прошло"))
        ui.now = 142
        #expect(ui.subtitle.contains("Прошло 12 с"))
    }

    @Test func buttonsFollowState() {
        func buttons(_ ui: GuardUIState) -> [Bool] { [ui.canTurnOn, ui.canTurnOff] }
        #expect(buttons(state(statusResponse(tunnelText))) == [false, true])
        #expect(buttons(state(statusResponse(openText))) == [false, true])
        #expect(buttons(state(statusResponse(offText, code: 1))) == [true, false])
        #expect(buttons(state(statusResponse(failedText, code: 1))) == [true, true])
        #expect(buttons(state()) == [false, false])
        // Пробный срок: защиту можно оставить насовсем и пока он идёт, и когда вышел.
        for (text, code) in [(tunnelText + "Пробный режим до: 2026-01-01 10:00:00\n", Int32(0)), (trialOverText, 0)] {
            #expect(buttons(state(statusResponse(text, code: code))) == [true, true] && state(statusResponse(text, code: code)).canKeep)
        }
        #expect(!state(statusResponse(failedText + "Пробный режим до: 2026-01-01 10:00:00\n", code: 1)).canKeep)
        // Оборванный off можно повторить: сеть закрыта запасным барьером или защита вернётся сама.
        for tail in ["Запасной барьер: выключены сетевые службы: Wi-Fi;", "ВНИМАНИЕ: автозапуск службы local.vpn-guard не отключён, после перезагрузки она вернётся"] {
            #expect(buttons(state(statusResponse(offText + tail, code: 1))) == [true, true])
        }
    }

    @Test func trialIsKeptWithSimpleWords() {
        var ui = state(statusResponse(trialOverText))
        #expect(ui.title == "Интернет закрыт" && ui.subtitle.hasPrefix("Пробный срок вышел. Оставь защиту"))
        #expect(ui.notes.isEmpty && ui.helpTopic == nil)
        ui.ask(.on)
        let began = ui.begin(.on)
        #expect(began && ui.title == "Оставляю защиту…")
        ui.finished(.success(BridgeResponse(command: .on, exitCode: 0)), at: 101)
        ui.refreshed(statusResponse(tunnelText), at: 102)
        #expect(!ui.canKeep && !ui.canTurnOn)
        // Обычное включение своих слов не теряет.
        ui.refreshed(statusResponse(offText, code: 1), at: 103)
        ui.ask(.on)
        _ = ui.begin(.on)
        #expect(ui.title == "Включаю защиту…")
    }

    /// «Что делать?» ведёт к нужному вопросу и не мелькает, когда всё в порядке или пройдёт само.
    @Test func helpMatchesState() {
        func topic(_ detail: String, user: String = "mac") -> HelpTopic? {
            let text = tunnelText.replacingOccurrences(of: "tunnel (VPN через utun9)", with: "closed (\(detail))").replacingOccurrences(of: "На экране: mac", with: "На экране: \(user)")
            return state(statusResponse("Профиль с VPN: mac\nВторой профиль: family\n" + text)).helpTopic
        }
        #expect(topic("VPN не работает: сервер VPN ещё не ответил") == .noInternet)
        #expect(topic("mac ещё работает: Finder (640)", user: "family") == .secondAccount)
        for detail in ["запуск", "поднимаю VPN", "жду Wi-Fi", "закрываю фоновые службы mac", "проверяю, что mac вышел полностью"] { #expect(topic(detail) == nil) }
        for text in [tunnelText, openText] { #expect(state(statusResponse(text)).helpTopic == nil) }
        #expect(state(statusResponse(offText, code: 1)).helpTopic == nil && state().helpTopic == nil)
        #expect(state(statusResponse(failedText, code: 1)).helpTopic == .noInternet)
        var ui = state()
        ui.refreshFailed(.timedOut)
        #expect(ui.helpTopic == .bridge)
        // Идёт обновление в Терминале: советовать перезагрузку нельзя.
        for failure in [BridgeFailure.busy, .stillRunning] { ui.refreshFailed(.rejected(failure)); #expect(ui.helpTopic == nil) }
        // Гостю и всем, кого нет в настройках, выход из рабочего профиля не поможет.
        #expect(topic("на экране не mac и не family", user: "guest") == .otherAccount)
        let single = tunnelText.replacingOccurrences(of: "tunnel (VPN через utun9)", with: "closed (на экране не mac)").replacingOccurrences(of: "На экране: mac", with: "На экране: home")
        #expect(state(statusResponse("Профиль с VPN: mac\nВторой профиль: не задан\nВариант профилей: one\n" + single)).helpTopic == .otherAccount)
        let all = "Профиль с VPN: mac\nВторой профиль: не задан\nВариант профилей: all\n" + single.replacingOccurrences(of: "на экране не mac", with: "VPN не работает: нет туннеля")
        #expect(state(statusResponse(all)).helpTopic == .noInternet)
    }

    /// Выключение оборвалось: повторить его можно прямо здесь, и три строки о следствиях не нужны.
    @Test func unfinishedOffIsRepeated() {
        let ui = state(statusResponse(offText + "ПЛОХО: запрет ещё стоит, повтори off\n", code: 1))
        #expect(ui.indicator == .failed && ui.subtitle.hasPrefix("Выключение не закончено") && ui.notes.isEmpty)
        #expect(ui.canTurnOff && ui.canTurnOn && ui.helpTopic == .turnOff)
    }

    /// Незаконченную смену профилей лечит только вкладка «Профили». Чужая проблема рядом с ней видна всегда.
    @Test func unfinishedProfilesLeadToTheirTab() {
        let line = "ПЛОХО: настройка профилей не завершена, повтори profiles\n"
        let ui = state(statusResponse(tunnelText + Self.modes("all") + line, code: 1))
        #expect(ui.needsProfiles && ui.helpTopic == nil && ui.notes.isEmpty && ui.subtitle == "Смена профилей не закончена. Выбери вариант ещё раз.")
        // «Закрыт» говорим, только когда это подтвердила сама служба.
        let closed = state(statusResponse(tunnelText.replacingOccurrences(of: "tunnel (VPN через utun9)", with: "closed (жду Wi-Fi)") + Self.modes("all") + line, code: 1))
        #expect(closed.needsProfiles && closed.subtitle.hasPrefix("Смена профилей не закончена, интернет закрыт"))
        #expect(!state(statusResponse(openText + Self.modes("second", "home") + line, code: 1)).subtitle.contains("закрыт"))
        let worse = state(statusResponse(failedText + Self.modes("all") + line, code: 1))
        #expect(worse.needsProfiles && worse.helpTopic == .noInternet && worse.notes.map(\.text) == ["Файрвол выключен или правила другие"])
        #expect(!worse.subtitle.contains("интернет закрыт"))
        let off = state(statusResponse(offText + Self.modes("all") + line, code: 1))
        #expect(off.needsProfiles && off.title == "Защита выключена" && off.subtitle.hasPrefix("Смена профилей не закончена. Сначала"))
        #expect(!state(statusResponse(tunnelText + Self.modes("all"))).needsProfiles)
        // Оборвались и выключение, и смена: сначала выключение, но видно и то, и другое.
        let both = state(statusResponse(offText + Self.modes("all") + line + "ПЛОХО: запрет ещё стоит, повтори off\n", code: 1))
        #expect(!both.needsProfiles && both.canTurnOn && both.canTurnOff && both.subtitle.hasPrefix("Выключение не закончено") && both.notes.map(\.text).contains { $0.hasPrefix("Смена профилей не закончена") })
        // Работает одна служба из двух: сменить профили скрипт не даст, пока не включены обе.
        let half = state(statusResponse(tunnelText.replacingOccurrences(of: "Служба local.vpn-guard-watchdog: загружена", with: "ПЛОХО: служба local.vpn-guard-watchdog НЕ загружена") + Self.modes("all") + line, code: 1))
        #expect(!half.needsProfiles && !half.canChangeProfiles && half.canTurnOn && half.notes.count == 2)
    }

    /// Защита выключена, но проверка чего-то не прочитала: три ожидаемые строки скрыты, остальное видно.
    @Test func troubleIsShownWhileOff() {
        let broken = state(statusResponse(offText + "ОШИБКА: настройки не прочитаны\n", code: 1))
        #expect(broken.title == "Защита выключена" && broken.notes.map(\.text) == ["ОШИБКА: настройки не прочитаны"])
        // Снят ли запрет, неизвестно: выключенной защиту не называем и даём повторить.
        let unknown = state(statusResponse(offText + "ПЛОХО: не проверить, снят ли запрет, повтори off\n", code: 1))
        #expect(unknown.indicator == .failed && unknown.canTurnOff && unknown.subtitle.hasPrefix("Выключение не закончено"))
        #expect(!GuardStatus(parsing: offText + "ПЛОХО: не проверить, снят ли запрет, повтори off\n", exitCode: 1).confirms(.off, elapsed: 1))
    }

    /// «Все профили через VPN» с зелёным щитом - только когда это подтверждено сейчас.
    @Test func accessIsClaimedOnlyWhenKnown() {
        let all = Self.modes("all")
        #expect(state(statusResponse(tunnelText + all)).isAccessKnown && state(statusResponse(openText + all)).isAccessKnown && state(statusResponse(offText + all, code: 1)).isAccessKnown)
        #expect(!state(statusResponse(failedText + all, code: 1)).isAccessKnown && !state(statusResponse(trialOverText + all)).isAccessKnown)
        var ui = state(statusResponse(tunnelText + all))
        ui.now += 3600
        #expect(!ui.isAccessKnown)
        ui = state(statusResponse(tunnelText + all))
        ui.refreshFailed(.timedOut)
        #expect(!ui.isAccessKnown)
    }

    private static func modes(_ mode: String, _ second: String = "не задан") -> String { "Профиль с VPN: mac\nВторой профиль: \(second)\nВариант профилей: \(mode)\n" }

    @Test func profileChoice() {
        var ui = state(statusResponse(tunnelText + Self.modes("one")))
        #expect(ui.canChangeProfiles)
        for bad in [nil, ProfileMode.one, .second("a b"), .second("")] { ui.ask(.profiles, profiles: bad); #expect(ui.confirming == nil) }
        ui.ask(.profiles, profiles: .second("family"))
        #expect(ui.confirming == .profiles && ui.chosenProfiles == .second("family"))
        // Пока висел вопрос, то же самое сделали в Терминале.
        ui.refreshed(statusResponse(tunnelText + Self.modes("second", "family")), at: 101)
        #expect(ui.confirming == nil)
        ui.ask(.profiles, profiles: .all)
        let began = ui.begin(.profiles)
        #expect(began && ui.title == "Меняю профили…" && ui.subtitle.contains("пароль") && !ui.canChangeProfiles)
        // Старая защита о вариантах не говорит, а незавершённую смену можно повторить с тем же вариантом.
        #expect(!state(statusResponse(tunnelText)).canChangeProfiles)
        var broken = state(statusResponse(tunnelText + Self.modes("all") + "ПЛОХО: настройка профилей не завершена, повтори profiles\n", code: 1))
        broken.ask(.profiles, profiles: .all)
        #expect(broken.confirming == .profiles)
        // Работает и при выключенной защите.
        #expect(state(statusResponse(offText + Self.modes("one"), code: 1)).canChangeProfiles)
    }

    @Test @MainActor func profileDraft() {
        let one = GuardStatus(parsing: Self.modes("one"), exitCode: 0), second = GuardStatus(parsing: Self.modes("second", "home"), exitCode: 0)
        #expect(ProfileDraft().mode(one, ["home"]) == .one && ProfileDraft(.all).mode(one, []) == .all)
        #expect(ProfileDraft(.second).mode(one, ["home"]) == .second("home"))
        // Из нескольких выбирает человек, а не приложение.
        #expect(ProfileDraft(.second).mode(one, ["home", "kids"]) == nil && ProfileDraft(.second, name: "kids").mode(one, ["home", "kids"]) == .second("kids"))
        #expect(ProfileDraft().mode(second, ["home", "kids"]) == .second("home"))
        // Выбранного раньше профиля больше нет.
        #expect(ProfileDraft().mode(second, ["kids", "guest1"]) == nil && ProfileDraft(.second).mode(second, []) == nil)
    }

    /// Файл без имени: новая защита даёт его сама, поэтому другие серверы выбрать можно.
    @Test func namelessServerDoesNotBlockChoice() {
        #expect(state(statusResponse(tunnelText + "Можно выбрать: JP-5\n")).switchableServers.isEmpty)
        #expect(state(statusResponse(tunnelText + Self.modes("one") + "Можно выбрать: JP-5\n")).switchableServers.count == 1)
    }

    /// Команда, которая снимает защиту, есть только в последнем вопросе и только после предупреждения.
    @Test func turningOffIsTheLastAdvice() throws {
        func turnsOff(_ line: HelpTopic.Line) -> Bool { if case .command(let text) = line { text.hasSuffix(" off") } else { false } }
        #expect(HelpTopic.allCases.filter { $0.lines.contains(where: turnsOff) } == [.turnOff] && HelpTopic.allCases.last == .turnOff)
        guard case .warning = try #require(HelpTopic.turnOff.lines.first) else { Issue.record("нет предупреждения"); return }
    }

    @Test func errorHidesOldStateButAllowsTurningOn() {
        var ui = state(statusResponse(tunnelText))
        ui.refreshFailed(.timedOut)
        #expect(ui.indicator == .unknown)
        #expect(ui.subtitle == GuardError.timedOut.message)
        #expect(ui.canTurnOn)
        ui.refreshed(statusResponse(tunnelText), at: 101)
        #expect(ui.indicator == .closed)
    }

    @Test func staleDataIsUnknown() {
        var ui = state(statusResponse(tunnelText))
        ui.now = 100 + GuardUIState.staleAfter - 1
        #expect(ui.indicator == .closed)
        ui.now += 1
        #expect(ui.indicator == .unknown)
        // Ответ свежий, а сама служба молчит почти минуту.
        #expect(state(statusResponse(tunnelText.replacingOccurrences(of: "обновлён 1 с назад", with: "обновлён 50 с назад"))).indicator == .unknown)
        #expect(state(statusResponse(trialOverText.replacingOccurrences(of: "обновлён 1 с назад", with: "обновлён 50 с назад"))).indicator == .closed)
        var trial = state(statusResponse(tunnelText + "Пробный режим до: завтра\n"))
        trial.now += 60
        #expect(!trial.canKeep)
    }

    @Test(arguments: [(GuardCommand.off, tunnelText, Int32(0)), (.on, offText, 1)])
    func actionNeedsConfirmation(command: GuardCommand, text: String, code: Int32) {
        var ui = state(statusResponse(text, code: code))
        let withoutAsking = ui.begin(command)
        ui.ask(command)
        #expect(ui.confirming == command)
        ui.cancel()
        let afterCancel = ui.begin(command)
        ui.ask(command)
        let other = ui.begin(command == .on ? .off : .on)
        let afterAsking = ui.begin(command)
        let twice = ui.begin(command)
        #expect([withoutAsking, afterCancel, other, afterAsking, twice] == [false, false, false, true, false])
        #expect(ui.running == command)
        #expect(ui.confirming == nil)
        #expect(ui.indicator == .unknown)
    }

    @Test func unavailableActionIsNotAsked() {
        var ui = state(statusResponse(tunnelText))
        ui.ask(.on)
        #expect(ui.confirming == nil)
        ui.ask(.off)
        // Пока висел вопрос, защиту выключили из терминала.
        ui.refreshed(statusResponse(offText, code: 1), at: 101)
        #expect(ui.confirming == nil)
    }

    @Test func onlyListedServerCanBeChosen() throws {
        let list = "Сервер VPN: US-MA-301\nМожно выбрать: JP-5 NL-12\n"
        let us = try #require(ServerName("US-MA-301")), nl = try #require(ServerName("NL-12")), jp = try #require(ServerName("JP-5"))
        var ui = state(statusResponse(tunnelText + list))
        #expect(ui.switchableServers == [nl, jp])
        for bad in [nil, us, ServerName("CH-1")] { ui.ask(.use, server: bad); #expect(ui.confirming == nil) }
        ui.ask(.use, server: nl)
        #expect(ui.confirming == .use && ui.chosen == nl)
        // Пока висел вопрос, сервер сменили из терминала.
        ui.refreshed(statusResponse(tunnelText + "Сервер VPN: NL-12\nМожно выбрать: JP-5 US-MA-301\n"), at: 101)
        #expect(ui.confirming == nil)
        ui.ask(.use, server: us)
        let began = ui.begin(.use)
        #expect(began && ui.running == .use && ui.look == .working && ui.subtitle.contains("защита не снимается") && ui.switchableServers.isEmpty)
        // При выключенной защите выбрать можно, без списка или при ошибке - нет.
        #expect(state(statusResponse(offText + list, code: 1)).switchableServers == [nl, jp])
        #expect(state(statusResponse(tunnelText)).switchableServers.isEmpty)
        var failed = state(statusResponse(tunnelText + list))
        failed.refreshFailed(.timedOut)
        #expect(failed.switchableServers.isEmpty)
    }

    @Test func oldStatusIsForgottenAfterAction() {
        var ui = state(statusResponse(tunnelText))
        ui.ask(.off)
        _ = ui.begin(.off)
        #expect(ui.running == .off)
        ui.finished(.failure(.rejected(.notAuthorized)), at: 110)
        #expect(ui.indicator == .unknown)
        #expect(ui.actionError == .rejected(.notAuthorized))
        #expect(ui.running == nil)
    }

    /// Паузы нет, и причина названа.
    @Test func pauseIsUnavailable() {
        #expect(GuardCommand(rawValue: "pause") == nil)
        #expect(GuardUIState.pauseUnavailable == "Недоступно до реализации безопасной паузы в vpn-guard.")
    }

    @Test func liveWithoutInstallationCannotAct() {
        for installation in [InstallationState.notInstalled, .bridgeMissing] {
            var ui = state(statusResponse(tunnelText), installation: installation)
            #expect(!ui.canTurnOn && !ui.canTurnOff)
            ui.ask(.on)
            _ = ui.begin(.on)
            #expect(ui.running == nil)
        }
    }

    @Test func symbolsExistAndDiffer() {
        let names = GuardLook.allCases.map(\.symbolName)
        #expect(Set(names).count == names.count)
        for name in names { #expect(NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil) }
    }
}
