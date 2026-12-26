import Foundation
import GuardCore
import ProxyRelay
import SwiftUI
import Testing
@testable import GuardUI

private func hasRussian(_ text: String) -> Bool { text.contains(/[а-яА-ЯёЁ]/) }

/// Английский интерфейс: ни в одном состоянии не остаётся русских слов, а решения принимаются по-прежнему по русскому выводу службы.
@Suite struct EnglishTests {
    private func texts(_ ui: GuardUIState) -> [String] {
        [ui.title, ui.subtitle, ui.freshness ?? "", GuardUIState.pauseUnavailable] + ui.notes.map(\.text)
    }

    @Test func everyState() {
        let servers = "Сервер VPN: NL-1\nМожно выбрать: US-CA-2\n", closed = { (why: String) in
            tunnelText.replacingOccurrences(of: "tunnel (VPN через utun9)", with: "closed (\(why))")
        }
        let family = "На экране: family\nmac: ещё работает - Finder (640) и ещё 118\nВНИМАНИЕ: быстрое переключение включено, у family сети не будет\n"
        let accounts = "Профиль с VPN: mac\nВторой профиль: family\nВариант профилей: second\n"
        let outputs = [tunnelText + accounts + "ВНИМАНИЕ: профиля family нет в macOS, обычного интернета у него не будет\n", tunnelText + accounts + servers,
                       tunnelText, tunnelText + servers, openText, failedText, offText, offText + "Прокси: включён\n", openText + family, tunnelText + "Сервер VPN: NL-1\n",
                       failedText + "Запасной барьер: выключены сетевые службы: Wi-Fi;Ethernet;\n",
                       tunnelText + "Пробный срок вышел: у mac сеть закрыта. on - оставить защиту, off - снять\n",
                       tunnelText.replacingOccurrences(of: "7 с назад", with: "7 с назад, но только внутри Mac")]
            + ["запуск", "поднимаю VPN", "жду Wi-Fi", "жду повтора VPN", "VPN не работает: сервер VPN ещё не ответил", "VPN не работает: нет туннеля", "сеть сменилась", "mac ещё работает: Finder (640)", "закрываю фоновые службы mac", "проверяю, что mac вышел полностью", "фоновые службы mac не закрываются: cfprefsd (920) и ещё 3", "mac вышел, но ещё работают: tmux (923)", "профиля family нет в macOS", "настройка профилей не завершена, повтори profiles", "включено быстрое переключение пользователей"].map { closed($0) + servers }
        Language.$local.withValue(.en) {
            for installation in [InstallationState.ready, .bridgeMissing, .notInstalled] {
                var empty = GuardUIState(installation: installation, now: 100)
                #expect(!texts(empty).contains(where: hasRussian))
                for error in [GuardError.bridgeNotInstalled, .guardNotInstalled] {
                    empty.refreshFailed(error)
                    #expect(!texts(empty).contains(where: hasRussian))
                }
            }
            for output in outputs {
                var ui = GuardUIState(installation: .ready, now: 100)
                ui.refreshed(statusResponse(output), at: 100)
                #expect(!texts(ui).contains(where: hasRussian), "\(texts(ui))")
                for command in [GuardCommand.on, .off, .use, .profiles] {
                    var running = ui
                    running.ask(command, server: ServerName("US-CA-2"), profiles: .all)
                    guard running.begin(command) else { continue }
                    running.now += 30
                    #expect(!texts(running).contains(where: hasRussian))
                }
                ui.now += 100
                #expect(!texts(ui).contains(where: hasRussian))
            }
        }
    }

    @Test func wording() {
        func ui(_ output: String) -> GuardUIState {
            var ui = GuardUIState(installation: .ready, now: 100)
            ui.refreshed(statusResponse(output), at: 100)
            return ui
        }
        Language.$local.withValue(.en) {
            #expect(ui(failedText).subtitle == "The pf firewall does not turn on.")
            #expect(ui(failedText).notes.map(\.text) == ["The firewall is off or its rules are different"])
            #expect(ui(failedText).indicator == .failed)
            #expect(ServerName("US-CA-229")?.place == "USA, California")
            #expect(ServerName("UK-1")?.place == "United Kingdom")
            #expect(DetailTab.allCases.map(\.title) == ["VPN", "Proxy", "Accounts", "Speed", "General", "Status", "Log", "Diagnostics", "Help"])
            #expect(!DetailTab.allCases.map(\.explanation).contains(where: hasRussian))
        }
    }

    /// Единственное русское слово в английской помощи - папка «Защита» в образе: так она и называется.
    @Test func help() {
        Language.$local.withValue(.en) {
            for topic in HelpTopic.allCases {
                #expect(!hasRussian(topic.title))
                for line in topic.lines { #expect(!hasRussian("\(line)".replacingOccurrences(of: "/Volumes/VPNALL/Защита", with: "")
                .replacingOccurrences(of: "«Обновлено» (updated)", with: ""))) }
            }
        }
    }

    /// Цвет зависит от русского оригинала и при переводе не теряется.
    @Test func reports() {
        let journal = """
        == /var/log/vpn-guard.log
        2026-12-25 09:00:11 Режим: tunnel. VPN через utun9
        2026-12-25 09:01:00 ОШИБКА: нет файла настроек /x
        вторая строка
        == /var/log/vpn-guard-watchdog.log
        2026-12-25 09:00:07 Основная служба работает
        """
        Language.$local.withValue(.en) {
            let shown = ReportText.timeline(journal)
            #expect(String(shown.characters) == """
            December 25, 2026
            09:00:07  watchdog  The main service is running
            09:00:11  service   Mode: tunnel. VPN through utun9
            09:01:00  service   ERROR: no settings file /x
                                вторая строка

            """)
            #expect(shown.runs.contains { $0.foregroundColor == StatusInk.red } && shown.runs.contains { $0.foregroundColor == StatusInk.green })
            let report = ReportText.styled("НЕТ   Сторож: /b\nесть  Служба: /a\nПЛОХО: ключ открыт")
            #expect(String(report.characters) == "NO    Watchdog: /b\nyes   Service: /a\nBAD: the key is NOT protected")
            #expect(report.runs.filter { $0.foregroundColor == StatusInk.red }.count == 2)
        }
    }

    @Test @MainActor func proxyMessages() async throws {
        let model = GuardModel(service: FakeService(), installation: { InstallationProbe { _ in true } })
        let proxy = ProxyModel(model: model, store: MemoryStore(), old: OldStore(), preferences: .temporary())
        for (host, port, user) in [("", "1", ""), ("192.0.2.1", "0", ""), ("192.0.2.1", "1080", "user")] {
            proxy.edit()
            proxy.draft.kind = .socks5
            (proxy.draft.host, proxy.draft.port, proxy.draft.user) = (host, port, user)
            await proxy.save(connect: true)
            // Одно и то же сообщение меняет язык вместе с приложением.
            #expect(try hasRussian(#require(Language.$local.withValue(.ru) { proxy.problem })))
            #expect(try !hasRussian(#require(Language.$local.withValue(.en) { proxy.problem })))
        }
    }
}
