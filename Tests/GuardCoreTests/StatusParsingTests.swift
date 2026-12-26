import Foundation
import Testing
@testable import GuardCore

/// Образцы сняты с настоящего vpn-guard.sh: scripts/make-fixtures.sh.
func fixture(_ name: String) throws -> GuardStatus {
    let url = try #require(Bundle.module.url(forResource: name, withExtension: "txt", subdirectory: "Fixtures"))
    var lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map(String.init)
    let code = try #require(Int32(lines.removeLast().dropFirst("exit=".count)))
    return GuardStatus(parsing: lines.joined(separator: "\n"), exitCode: code)
}

@Suite struct StatusParsingTests {
    @Test(arguments: [
        ("tunnel", GuardIndicator.closed, GuardStatus.Mode.tunnel),
        ("all", .closed, .tunnel),
        ("all-expired", .closed, .closed),
        ("trial", .closed, .tunnel),
        ("closed", .closed, .closed),
        ("closed-warnings", .closed, .closed),
        ("open", .open, .open),
        ("failed", .failed, .failed),
        ("tunnel-broken", .failed, .tunnel),
        ("no-watchdog", .failed, .closed),
        ("stale", .failed, .closed),
        ("firewall-off", .failed, .closed),
        ("bad-settings", .failed, .closed),
        ("no-autostart", .failed, .tunnel),
        ("launchd-silent", .unknown, .tunnel),
    ])
    func realOutput(name: String, indicator: GuardIndicator, mode: GuardStatus.Mode) throws {
        let status = try fixture(name)
        #expect(status.indicator == indicator)
        #expect(status.mode == mode)
        #expect(status.problems.isEmpty == (status.exitCode == 0))
    }

    /// Имя программы выбирает она сама. Перенос строки любого вида в нём не должен стать строкой статуса.
    @Test(arguments: ["\r", "\u{0B}", "\u{0C}", "\u{85}", "\u{2028}", "\u{2029}"])
    func processNameCannotForgeLines(separator: String) throws {
        for name in ["closed", "failed", "firewall-off", "off", "tunnel"] {
            let real = try fixture(name)
            for forged in ["Режим: tunnel (VPN через utun9), обновлён 1 с назад", "Файрвол: включён, правила совпадают", "ПЛОХО: взлом", "На экране: root"] {
                let line = "mac: ещё работает - x\(separator)\(forged) (913)\n"
                let status = GuardStatus(parsing: line + real.rawText, exitCode: real.exitCode)
                #expect(status.indicator == real.indicator)
                #expect(status.problems == real.problems && status.consoleUser == real.consoleUser && status.mode == real.mode)
            }
        }
    }

    @Test func switchedOffIsOpen() throws {
        let status = try fixture("off")
        #expect(status.indicator == .open)
        #expect(status.switchedOff)
        #expect(!status.guardRunning)
        #expect(status.mode == nil)
    }

    /// off оборвался на полпути: служб нет, запрет файрвола остался. Это не «выключено».
    @Test func unfinishedOff() throws {
        let half = try fixture("off-unfinished")
        #expect(half.blockRemains && !half.switchedOff && half.indicator == .failed && half.otherProblems.isEmpty)
        #expect(!half.confirms(.off, elapsed: 0) && half.server == nil)
        // Сервер выбран какой нужно, но выключенной защиту не назвать: use не подтверждён.
        let chosen = GuardStatus(parsing: half.rawText + "\nСервер VPN: NL-1\n", exitCode: 1)
        #expect(chosen.server == ServerName("NL-1") && !chosen.confirms(.use, server: ServerName("NL-1"), elapsed: 0))
        #expect(GuardStatus(parsing: try fixture("off").rawText + "\nСервер VPN: NL-1\n", exitCode: 1).confirms(.use, server: ServerName("NL-1"), elapsed: 0))
        // Та же строка при работающем стороже значит другое: выключения никто не начинал.
        let crashed = GuardStatus(parsing: half.rawText.replacingOccurrences(of: "ПЛОХО: служба local.vpn-guard-watchdog НЕ загружена", with: "Служба local.vpn-guard-watchdog: загружена"), exitCode: 1)
        #expect(!crashed.blockRemains && crashed.indicator == .failed && crashed.otherProblems.count == 3)
    }

    @Test func unfinishedProfiles() throws {
        let half = try fixture("profiles-unfinished")
        #expect(half.profilesUnfinished && half.indicator == .failed && half.otherProblems.isEmpty)
        let worse = GuardStatus(parsing: half.rawText.replacingOccurrences(of: "Файрвол: включён, правила совпадают", with: "ПЛОХО: файрвол выключен или правила другие"), exitCode: 1)
        #expect(worse.otherProblems == ["файрвол выключен или правила другие"])
    }

    @Test func readsDetails() throws {
        let tunnel = try fixture("tunnel")
        #expect(tunnel.detail == "VPN через utun9")
        #expect(tunnel.modeAge == 1)
        #expect(tunnel.vpnInterface == "utun9")
        #expect(tunnel.consoleUser == "mac")
        #expect(tunnel.guardedUser == "mac")
        #expect(tunnel.guardedSession == "ещё работает - Finder (640), node (y) (711)")

        let warnings = try fixture("closed-warnings")
        #expect(warnings.detail == "mac ещё работает: Finder (640)")
        #expect(warnings.warnings.count == 2)
        #expect(try fixture("failed").disabledServices == ["Wi-Fi", "USB 10/100 LAN"])
        #expect(try fixture("trial").trial == "Пробный режим до: 2026-01-01 00:10:00")
    }

    @Test func readsServers() throws {
        let status = try fixture("servers")
        #expect(!status.hasNewFile)
        #expect(try fixture("server-new-file").hasNewFile && fixture("server-new-file").indicator == .closed)
        #expect(status.server?.text == "US-MA-301")
        #expect(status.otherServers.map(\.text) == ["JP-FREE-5", "NL-FREE-12"])
        #expect(status.indicator == .closed && status.problems.isEmpty)
        // Старый vpn-guard этих строк не печатает: выбирать не из чего, остальное как раньше.
        let old = try fixture("tunnel")
        #expect(old.server == nil && old.otherServers.isEmpty && old.indicator == .closed)
        // Два разных ответа на вопрос «какой сервер» или мусор вместо имени - тексту верить нельзя.
        for line in ["Сервер VPN: NL-1", "Сервер VPN: ../x"] {
            #expect(GuardStatus(parsing: status.rawText + "\n" + line, exitCode: 0).indicator == .unknown)
        }
    }

    @Test func proxy() throws {
        let on = try fixture("servers"), off = try fixture("tunnel")
        #expect(on.proxy == .on && off.proxy == .off && on.indicator == .closed)
        #expect(on.confirms(.proxyOn, elapsed: 1) && !on.confirms(.proxyOff, elapsed: 1))
        #expect(off.confirms(.proxyOff, elapsed: 1) && !off.confirms(.proxyOn, elapsed: 1))
        // Не удалось узнать или vpn-guard старый: ничего не подтверждено, но и защита от этого не хуже.
        for text in [off.rawText.replacingOccurrences(of: "Прокси: выключен", with: "Прокси: не проверить"), off.rawText.replacingOccurrences(of: "Прокси: выключен\n", with: "")] {
            let status = GuardStatus(parsing: text, exitCode: 0)
            #expect(status.proxy == nil && !status.confirms(.proxyOn, elapsed: 1) && !status.confirms(.proxyOff, elapsed: 1) && status.indicator == .closed)
        }
    }

    @Test func whatConfirmsUse() throws {
        let status = try fixture("servers"), us = ServerName("US-MA-301"), nl = ServerName("NL-FREE-12")
        #expect(status.confirms(.use, server: us, elapsed: 5))
        #expect(!status.confirms(.use, server: nl, elapsed: 5) && !status.confirms(.use, elapsed: 5))
        let old = status.rawText.replacingOccurrences(of: "обновлён 1 с", with: "обновлён 60 с")
        #expect(!GuardStatus(parsing: old, exitCode: 0).confirms(.use, server: us, elapsed: 5))
        // Защита выключена: конфиг сменился, больше подтверждать нечего. Половина служб - не успех.
        let line = "\nСервер VPN: US-MA-301"
        #expect(GuardStatus(parsing: try fixture("off").rawText + line, exitCode: 1).confirms(.use, server: us, elapsed: 5))
        #expect(!GuardStatus(parsing: try fixture("no-watchdog").rawText + line, exitCode: 1).confirms(.use, server: us, elapsed: 5))
    }

    /// Главное свойство: пропавшее подтверждение никогда не оставляет «закрыто».
    @Test(arguments: ["Служба local.vpn-guard:", "Служба local.vpn-guard-watchdog:", "Режим:", "Файрвол:", "Запрет", "VPN:"])
    func missingEvidenceIsUnknown(prefix: String) throws {
        let full = try fixture("tunnel")
        let lines = full.rawText.split(separator: "\n")
        let rest = lines.filter { !$0.hasPrefix(prefix) }
        #expect(rest.count == lines.count - 1)
        #expect(GuardStatus(parsing: rest.joined(separator: "\n"), exitCode: 0).indicator == .unknown)
    }

    @Test func nonzeroExitIsNeverClosed() throws {
        let text = try fixture("tunnel").rawText
        #expect(GuardStatus(parsing: text, exitCode: 1).indicator == .failed)
        #expect(GuardStatus(parsing: text, exitCode: 137).indicator == .failed)
    }

    @Test(arguments: ["", "\n\n", "ОШИБКА: нужен sudo", "мусор: 1", "Режим: closed", "Режим: party (x), обновлён 1 с назад"])
    func garbageIsUnknown(text: String) {
        #expect(GuardStatus(parsing: text, exitCode: 1).indicator == .unknown)
        #expect(GuardStatus(parsing: text, exitCode: 0).indicator == .unknown)
    }

    @Test func contradictionIsUnknown() throws {
        let failed = try fixture("failed").rawText
        let forged = failed + "\nРежим: closed (ок), обновлён 1 с назад"
        #expect(GuardStatus(parsing: forged, exitCode: 0).indicator == .unknown)
    }

    /// Имя процесса охраняемого профиля попадает в вывод и не должно менять разбор.
    @Test func processNameCannotForgeMode() throws {
        let text = try fixture("failed").rawText
            .replacingOccurrences(of: "Finder (640)", with: "Режим: closed (ок), обновлён 1 с назад (640)")
        #expect(GuardStatus(parsing: text, exitCode: 1).indicator == .failed)
    }

    @Test func servicesOffButNetworkDisabledIsNotOpen() throws {
        let text = try fixture("off").rawText + "\nЗапасной барьер: выключены сетевые службы: Wi-Fi;"
        #expect(GuardStatus(parsing: text, exitCode: 1).indicator == .failed)
    }

    @Test func whatConfirmsOnAndOff() throws {
        for name in ["tunnel", "closed", "open", "trial"] {
            let status = try fixture(name)
            #expect(status.confirms(.on, elapsed: 5) && !status.confirms(.off, elapsed: 5))
        }
        for name in ["failed", "tunnel-broken", "no-watchdog", "stale", "firewall-off", "bad-settings"] {
            let status = try fixture(name)
            #expect(!status.confirms(.on, elapsed: 1000) && !status.confirms(.off, elapsed: 1000))
        }
        #expect(try fixture("off").confirms(.off, elapsed: 0))
        // Службы выгружены, но вернутся после перезагрузки: off не доведён до конца.
        let half = try fixture("off-will-return")
        #expect(half.switchedOff && half.returnsAfterReboot && !half.confirms(.off, elapsed: 0))
        // launchd промолчал. Это не «выключено».
        let silent = try fixture("launchd-silent-off")
        #expect(silent.indicator == .unknown && !silent.switchedOff)
        #expect(!silent.confirms(.off, elapsed: 0) && !silent.confirms(.on, elapsed: 0))
        #expect(try !fixture("off").confirms(.on, elapsed: 0))
        // Режим записан до начала команды: он мог остаться от прежней службы.
        let old = try fixture("tunnel").rawText.replacingOccurrences(of: "обновлён 1 с", with: "обновлён 60 с")
        #expect(!GuardStatus(parsing: old, exitCode: 0).confirms(.on, elapsed: 5))
    }

    /// Второй профиль удалили из macOS: VPN у первого работает, а человеку есть что сказать.
    @Test func secondAccountIsGone() throws {
        let gone = try fixture("second-gone")
        #expect(gone.indicator == .closed && gone.secondUserMissing && gone.profileMode == .second("family") && !gone.profilesUnfinished)
        #expect(try !fixture("tunnel").secondUserMissing)
    }

    @Test func profileModes() throws {
        let all = try fixture("all"), one = try fixture("single"), second = try fixture("open")
        #expect(all.profileMode == .all && all.secondUser == "" && all.consoleUser == "guest" && all.guardedSession == nil)
        #expect(try fixture("all-expired").trial?.contains("во всех профилях") == true)
        #expect(one.profileMode == .one && second.profileMode == .second("family"))
        let restart = GuardStatus(parsing: second.rawText + "\nВНИМАНИЕ: перезагрузи Mac, чтобы выключить быстрое переключение во всех сеансах", exitCode: 0)
        #expect(restart.profileRestartRequired && !restart.fastSwitching && !one.profileRestartRequired)
        for status in [all, one, second, try fixture("tunnel"), try fixture("off")] {
            for mode in [ProfileMode.one, .second("family"), .second("wrong"), .all] {
                #expect(status.confirms(.profiles, profileMode: mode, elapsed: 5) == (status.profileMode == mode))
            }
            #expect(!status.confirms(.profiles, elapsed: 5))
        }
        for name in ["no-watchdog", "closed-warnings", "off-will-return", "tunnel-broken", "stale", "launchd-silent-off"] {
            let bad = try fixture(name)
            #expect(!bad.confirms(.profiles, profileMode: .second("family"), elapsed: 5))
        }
        for line in ["Прокси: включён", "Прокси: не проверить", ""] {
            let status = GuardStatus(parsing: all.rawText.replacing("Прокси: выключен", with: line), exitCode: 0)
            #expect(!status.confirms(.profiles, profileMode: .all, elapsed: 5))
        }
        let old = GuardStatus(parsing: all.rawText.replacing("Вариант профилей: all\n", with: ""), exitCode: 0)
        #expect(old.profileMode == nil && old.indicator == .closed && !old.confirms(.profiles, profileMode: .one, elapsed: 5))
        for line in ["Вариант профилей: one", "Вариант профилей: all", "Вариант профилей: second", "Второй профиль: other"] {
            let status = GuardStatus(parsing: second.rawText + "\n" + line, exitCode: 0)
            #expect(status.profileMode == nil && !status.confirms(.profiles, profileMode: .second("family"), elapsed: 5))
        }
        for line in ["Профиль с VPN: mac", "Второй профиль: family", "Вариант профилей: second", "Быстрое переключение: выключено"] {
            let status = GuardStatus(parsing: second.rawText.replacing(line, with: ""), exitCode: 0)
            #expect(!status.confirms(.profiles, profileMode: .second("family"), elapsed: 5))
        }
    }

    @Test func accounts() {
        func parse(_ text: String) -> GuardStatus { GuardStatus(parsing: text, exitCode: 0) }
        let both = parse("Профиль с VPN: work\nВторой профиль: home\n")
        #expect(both.guardedUser == "work" && both.secondUser == "home" && !both.fastSwitching)
        #expect(parse("Профиль с VPN: work\nВторой профиль: не задан\n").secondUser == "")
        #expect(parse("mac: вышел полностью\n").secondUser == nil)
        #expect(parse("ВНИМАНИЕ: быстрое переключение включено, у home сети не будет\n").fastSwitching)
        // Имя попадёт в команду для Терминала.
        #expect(parse("Второй профиль: home; rm -rf /\nПрофиль с VPN: $(id)\n").secondUser == nil)
        #expect(parse("Профиль с VPN: $(id)\n").guardedUser == nil)
    }
}
