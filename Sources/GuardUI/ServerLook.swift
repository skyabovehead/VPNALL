import Foundation
import GuardCore

/// Как сервер показан на экране.
extension ServerName {
    /// Код страны по стандарту: Proton пишет UK, а Великобритания - GB.
    private var region: String {
        let code = String(text.prefix(2))
        return code == "UK" ? "GB" : code
    }
    private var isKnownRegion: Bool { Locale.Region.isoRegions.contains { $0.identifier == region } }

    /// Страна по-русски; если код незнаком, сам код.
    public var country: String {
        if region == "US" { return "США" }
        return (isKnownRegion ? Locale(identifier: "ru_RU").localizedString(forRegionCode: region) : nil) ?? region
    }

    /// Страна, а для США и штат: `US-CA-229` - «США, Калифорния».
    public var place: String {
        let parts = text.split(separator: "-")
        guard region == "US", parts.count > 2, let state = Self.states[String(parts[1])] else { return country }
        return "\(country), \(state)"
    }

    public var flag: String {
        guard isKnownRegion else { return "🌐" }
        return String(String.UnicodeScalarView(region.unicodeScalars.compactMap { Unicode.Scalar(0x1F1E6 + $0.value - 0x41) }))
    }

    /// Имя для экрана: дефисы неразрывные, чтобы не рвалось на две строки.
    public var code: String { text.replacingOccurrences(of: "-", with: "\u{2011}") }

    /// Подписи для списка. Код добавляется, только если иначе два сервера не различить.
    public static func labels(_ servers: [ServerName]) -> [(server: ServerName, label: String)] {
        let count = Dictionary(grouping: servers, by: \.place).mapValues(\.count)
        return servers.map { server in
            (server, "\(server.flag)  \(server.place)" + (count[server.place, default: 0] > 1 ? " (\(server.code))" : ""))
        }
    }

    private static let states = [
        "AK": "Аляска", "AL": "Алабама", "AR": "Арканзас", "AZ": "Аризона", "CA": "Калифорния", "CO": "Колорадо", "CT": "Коннектикут",
        "DC": "Вашингтон, округ Колумбия", "DE": "Делавэр", "FL": "Флорида", "GA": "Джорджия", "HI": "Гавайи", "IA": "Айова", "ID": "Айдахо",
        "IL": "Иллинойс", "IN": "Индиана", "KS": "Канзас", "KY": "Кентукки", "LA": "Луизиана", "MA": "Массачусетс", "MD": "Мэриленд",
        "ME": "Мэн", "MI": "Мичиган", "MN": "Миннесота", "MO": "Миссури", "MS": "Миссисипи", "MT": "Монтана", "NC": "Северная Каролина",
        "ND": "Северная Дакота", "NE": "Небраска", "NH": "Нью-Гэмпшир", "NJ": "Нью-Джерси", "NM": "Нью-Мексико", "NV": "Невада",
        "NY": "Нью-Йорк", "OH": "Огайо", "OK": "Оклахома", "OR": "Орегон", "PA": "Пенсильвания", "RI": "Род-Айленд", "SC": "Южная Каролина",
        "SD": "Южная Дакота", "TN": "Теннесси", "TX": "Техас", "UT": "Юта", "VA": "Виргиния", "VT": "Вермонт", "WA": "штат Вашингтон",
        "WI": "Висконсин", "WV": "Западная Виргиния", "WY": "Вайоминг",
    ]
}
