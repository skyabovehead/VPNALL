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

func statusResponse(_ text: String, code: Int32 = 0) -> BridgeResponse {
    BridgeResponse(command: .status, exitCode: code, output: text)
}

@Suite struct GuardUIStateTests {
    private func state(_ response: BridgeResponse? = nil, source: GuardSource = .live, installation: InstallationState = .ready) -> GuardUIState {
        var ui = GuardUIState(source: source, installation: installation, now: 100)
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
        // Оборванный off можно повторить: сеть закрыта запасным барьером или защита вернётся сама.
        for tail in ["Запасной барьер: выключены сетевые службы: Wi-Fi;", "ВНИМАНИЕ: автозапуск службы local.vpn-guard не отключён, после перезагрузки она вернётся"] {
            #expect(buttons(state(statusResponse(offText + tail, code: 1))) == [true, true])
        }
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
        ui.now = 100 + GuardUIState.staleAfter
        #expect(ui.indicator == .closed)
        ui.now += 1
        #expect(ui.indicator == .unknown)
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

    /// Паузы нет ни в рабочем режиме, ни в демо, и причина названа.
    @Test func pauseIsUnavailable() {
        #expect(GuardCommand(rawValue: "pause") == nil)
        #expect(GuardUIState.pauseUnavailable == "Недоступно до реализации безопасной паузы в vpn-guard.")
    }

    @Test func demoIsAlwaysMarked() {
        for installation in [InstallationState.notInstalled, .bridgeMissing, .ready] {
            let ui = state(statusResponse(tunnelText), source: .demo, installation: installation)
            #expect(ui.menuBarText.hasPrefix("Демо"))
            #expect(ui.banner?.contains("ничего не меняется") == true)
        }
        #expect(state(source: .demo, installation: .notInstalled).banner?.contains("требуется установка") == true)
    }

    @Test func liveWithoutInstallationCannotAct() {
        for installation in [InstallationState.notInstalled, .bridgeMissing] {
            var ui = state(statusResponse(tunnelText), installation: installation)
            #expect(!ui.canTurnOn && !ui.canTurnOff)
            ui.ask(.on)
            _ = ui.begin(.on)
            #expect(ui.running == nil)
            #expect(ui.banner == nil)
        }
    }

    @Test func symbolsExistAndDiffer() {
        let names = GuardLook.allCases.map(\.symbolName)
        #expect(Set(names).count == names.count)
        for name in names { #expect(NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil) }
    }
}
