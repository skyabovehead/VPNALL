import GuardCore
import SwiftUI

/// Раскрашивает вывод vpn-guard. Цвет выбирается по словам службы, а показывается их перевод; журнал вдобавок собирается в одну ленту по времени.
enum ReportText {
    enum Mark { case good, bad, warning, heading, plain }

    static func mark(_ line: some StringProtocol) -> Mark {
        // В журнале перед сообщением стоят дата и время.
        let message = splitTime(line).message
        if ["ПЛОХО", "ОШИБКА", "КРИТИЧНО", "НЕТ "].contains(where: message.hasPrefix) { return .bad }
        if message.hasPrefix("ВНИМАНИЕ") { return .warning }
        if message.hasPrefix("ок ") || message.hasPrefix("есть ") { return .good }
        if message.hasPrefix("==") || message.hasPrefix("---") || message.hasSuffix(":") { return .heading }
        return .plain
    }

    /// `2026-12-25 16:51:50 Жду Wi-Fi` -> время и сообщение. Время пустое, если строка начинается иначе.
    static func splitTime(_ line: some StringProtocol) -> (time: String, message: String) {
        let line = String(line)
        guard let match = line.prefixMatch(of: /\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\s/) else { return ("", line) }
        return (String(match.output), String(line[match.range.upperBound...]))
    }

    static func styled(_ text: String) -> AttributedString {
        var result = AttributedString()
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        for (index, line) in lines.enumerated() {
            let parts = splitTime(line)
            var time = AttributedString(parts.time), message = AttributedString(ScriptText.message(parts.message) + (index == lines.count - 1 ? "" : "\n"))
            time.foregroundColor = .secondary
            switch mark(line) {
            case .bad: message.foregroundColor = StatusInk.red
            case .warning: message.foregroundColor = StatusInk.orange
            case .good:
                let end = message.characters.firstIndex(of: " ") ?? message.endIndex
                message[message.startIndex..<end].foregroundColor = StatusInk.green
            case .heading: message.inlinePresentationIntent = .stronglyEmphasized
            case .plain: break
            }
            result += time + message
        }
        return result
    }

    struct Entry: Equatable {
        var time: String
        var watchdog: Bool
        var text: String
    }

    /// Записи службы и сторожа по порядку времени. nil, если это не журнал в знакомом виде: тогда он показывается как есть.
    static func entries(_ journal: String) -> [Entry]? {
        var result: [Entry] = [], watchdog: Bool?
        for line in journal.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("== ") {
                watchdog = line.contains("watchdog")
                continue
            }
            guard let watchdog else { continue }
            let (time, message) = splitTime(line)
            if !time.isEmpty { result.append(Entry(time: time, watchdog: watchdog, text: message)) }
            // Продолжение многострочного сообщения.
            else if let last = result.indices.last, result[last].watchdog == watchdog { if !line.isEmpty { result[last].text += "\n\(line)" } }
            // Строка без времени в начале части: порядок не определить.
            else if !line.isEmpty { return nil }
        }
        // Сортировка устойчивая вручную: в одну секунду порядок записей каждой части сохраняется.
        return result.isEmpty ? nil : result.enumerated().sorted { ($0.element.time, $0.offset) < ($1.element.time, $1.offset) }.map(\.element)
    }

    static func timeline(_ journal: String) -> AttributedString {
        guard let entries = entries(journal) else { return styled(journal) }
        var result = AttributedString(), day = ""
        for entry in entries {
            let date = String(entry.time.prefix(10))
            if date != day {
                var heading = AttributedString((day.isEmpty ? "" : "\n") + title(date) + "\n")
                heading.inlinePresentationIntent = .stronglyEmphasized
                result += heading
                day = date
            }
            var time = AttributedString(entry.time.dropFirst(11).trimmingCharacters(in: .whitespaces) + "  ")
            var source = AttributedString(entry.watchdog ? tr("сторож  ", "watchdog  ") : tr("служба  ", "service   "))
            time.foregroundColor = .secondary
            source.foregroundColor = entry.watchdog ? StatusInk.purple : .secondary
            // Продолжение стоит под началом сообщения.
            var text = AttributedString(ScriptText.show(entry.text).replacingOccurrences(of: "\n", with: "\n" + String(repeating: " ", count: 10 + tr("служба  ",
                        "service   ").count)) + "\n")
            switch mark(entry.text) {
            case .bad: text.foregroundColor = StatusInk.red
            case .warning: text.foregroundColor = StatusInk.orange
            default: if entry.text.hasPrefix("Режим: tunnel") { text.foregroundColor = StatusInk.green }
            }
            result += time + source + text
        }
        return result
    }

    /// `2026-12-25` -> «25 декабря 2026» или «December 25, 2026».
    private static func title(_ date: String) -> String {
        let parts = date.split(separator: "-").compactMap { Int($0) }
        let months = ["января", "февраля", "марта", "апреля", "мая", "июня", "июля", "августа", "сентября", "октября", "ноября", "декабря"]
        let english = ["January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December"]
        guard parts.count == 3, months.indices.contains(parts[1] - 1) else { return date }
        return tr("\(parts[2]) \(months[parts[1] - 1]) \(parts[0])", "\(english[parts[1] - 1]) \(parts[2]), \(parts[0])")
    }
}
