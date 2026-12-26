import Foundation
import GuardCore

/// Как сервер показан на экране.
extension ServerName {
    /// Код страны по стандарту: Proton пишет UK, а Великобритания - GB.
    private var region: String {
        let code = String(text.prefix(2))
        return code == "UK" ? "GB" : code
    }
    private var isKnownRegion: Bool { region != "XX" && Locale.Region.isoRegions.contains { $0.identifier == region } }

    /// Страна на языке приложения; если код незнаком, сам код.
    public var country: String {
        if region == "US" { return tr("США", "USA") }
        // Так vpn-guard называет сервер, в файле которого имени не было.
        if region == "XX" { return tr("Без названия", "Unnamed") }
        return (isKnownRegion ? Locale(identifier: tr("ru_RU", "en_US")).localizedString(forRegionCode: region) : nil) ?? region
    }

    /// Страна, а для США и штат: `US-CA-229` - «США, Калифорния».
    public var place: String {
        let parts = text.split(separator: "-")
        guard region == "US", parts.count > 2, let state = Self.states[String(parts[1])] else { return country }
        return "\(country), \(tr(state.ru, state.en))"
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

    private static let states: [String: (ru: String, en: String)] = [
        "AK": ("Аляска", "Alaska"), "AL": ("Алабама", "Alabama"), "AR": ("Арканзас", "Arkansas"), "AZ": ("Аризона", "Arizona"),
        "CA": ("Калифорния", "California"), "CO": ("Колорадо", "Colorado"), "CT": ("Коннектикут", "Connecticut"),
        "DC": ("Вашингтон, округ Колумбия", "Washington, D.C."), "DE": ("Делавэр", "Delaware"), "FL": ("Флорида", "Florida"),
        "GA": ("Джорджия", "Georgia"), "HI": ("Гавайи", "Hawaii"), "IA": ("Айова", "Iowa"), "ID": ("Айдахо", "Idaho"),
        "IL": ("Иллинойс", "Illinois"), "IN": ("Индиана", "Indiana"), "KS": ("Канзас", "Kansas"), "KY": ("Кентукки", "Kentucky"),
        "LA": ("Луизиана", "Louisiana"), "MA": ("Массачусетс", "Massachusetts"), "MD": ("Мэриленд", "Maryland"), "ME": ("Мэн", "Maine"),
        "MI": ("Мичиган", "Michigan"), "MN": ("Миннесота", "Minnesota"), "MO": ("Миссури", "Missouri"),
        "MS": ("Миссисипи", "Mississippi"), "MT": ("Монтана", "Montana"), "NC": ("Северная Каролина", "North Carolina"),
        "ND": ("Северная Дакота", "North Dakota"), "NE": ("Небраска", "Nebraska"), "NH": ("Нью-Гэмпшир", "New Hampshire"),
        "NJ": ("Нью-Джерси", "New Jersey"), "NM": ("Нью-Мексико", "New Mexico"), "NV": ("Невада", "Nevada"),
        "NY": ("Нью-Йорк", "New York"), "OH": ("Огайо", "Ohio"), "OK": ("Оклахома", "Oklahoma"), "OR": ("Орегон", "Oregon"),
        "PA": ("Пенсильвания", "Pennsylvania"), "RI": ("Род-Айленд", "Rhode Island"), "SC": ("Южная Каролина", "South Carolina"),
        "SD": ("Южная Дакота", "South Dakota"), "TN": ("Теннесси", "Tennessee"), "TX": ("Техас", "Texas"), "UT": ("Юта", "Utah"),
        "VA": ("Виргиния", "Virginia"), "VT": ("Вермонт", "Vermont"), "WA": ("штат Вашингтон", "Washington"),
        "WI": ("Висконсин", "Wisconsin"), "WV": ("Западная Виргиния", "West Virginia"), "WY": ("Вайоминг", "Wyoming"),
    ]
}
