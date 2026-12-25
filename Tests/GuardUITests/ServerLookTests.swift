import Foundation
import GuardCore
import Testing
@testable import GuardUI

@Suite struct ServerLookTests {
    private func server(_ text: String) throws -> ServerName { try #require(ServerName(text)) }

    @Test(arguments: [("NL-825", "Нидерланды", "🇳🇱"), ("US-CA-229", "США, Калифорния", "🇺🇸"), ("US-MA-301", "США, Массачусетс", "🇺🇸"),
                      ("US-FREE-12", "США", "🇺🇸"), ("US-229", "США", "🇺🇸"), ("UK-7", "Великобритания", "🇬🇧"), ("XQ-1", "XQ", "🌐")])
    func places(name: String, place: String, flag: String) throws {
        #expect(try server(name).place == place && server(name).flag == flag)
    }

    @Test func labelsStayDistinct() throws {
        let labels = ServerName.labels(try ["NL-1", "US-CA-1", "US-WA-2", "NL-2"].map(server)).map(\.label)
        #expect(labels == ["🇳🇱  Нидерланды (NL\u{2011}1)", "🇺🇸  США, Калифорния", "🇺🇸  США, штат Вашингтон", "🇳🇱  Нидерланды (NL\u{2011}2)"])
    }
}

@Suite struct ReportTextTests {
    @Test(arguments: [("2026-12-25 15:52:02 ОШИБКА: правила", ReportText.Mark.bad), ("ПЛОХО: файрвол", .bad), ("ок    ключ закрыт", .good),
                      ("ВНИМАНИЕ: x", .warning), ("== /var/log/x", .heading), ("2026-12-25 15:52:02 Запуск", .plain), ("Окно", .plain), ("", .plain)])
    func marks(line: String, mark: ReportText.Mark) { #expect(ReportText.mark(line) == mark) }

    @Test func journalIsOneTimeline() throws {
        let journal = """
        == /var/log/vpn-guard.log
        2026-12-24 23:59:59 Запуск
        2026-12-25 15:52:02 ОШИБКА (1): pfctl
        вторая строка

        2026-12-25 15:52:04 Режим: tunnel. VPN
        == /var/log/vpn-guard-watchdog.log
        2026-12-25 15:52:02 Сторож
        """
        let entries = try #require(ReportText.entries(journal))
        #expect(entries.map(\.text) == ["Запуск", "ОШИБКА (1): pfctl\nвторая строка", "Сторож", "Режим: tunnel. VPN"])
        #expect(entries.map(\.watchdog) == [false, false, true, false])
        let shown = String(ReportText.timeline(journal).characters)
        #expect(shown.contains("24 декабря 2026") && shown.contains("15:52:02  сторож  Сторож"))
        // Незнакомый вид: ничего не теряется, текст как есть.
        for odd in ["просто текст", "== a.log\n(нет файла или он недоступен)\n2026-12-25 15:52:02 x"] {
            #expect(String(ReportText.timeline(odd).characters) == odd)
        }
    }

    /// Раскраска не меняет ни одного символа: скопированное должно совпадать с тем, что сказала служба.
    @Test func textIsUntouched() {
        for text in ["", "\n", "ок    a\n\n2026-12-25 15:52:02 ОШИБКА: б\nпродолжение\n", "без перевода строки"] {
            #expect(String(ReportText.styled(text).characters) == text)
        }
    }
}
