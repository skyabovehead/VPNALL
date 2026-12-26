import Foundation
import os

/// Язык приложения. Скрипты защиты и мост всегда говорят по-русски: их вывод разбирает `GuardStatus`,
/// а для показа его переводит `ScriptText`.
public enum Language: String, CaseIterable, Sendable {
    case ru, en

    private static let chosen = OSAllocatedUnfairLock(initialState: Language.ru)
    /// Язык для одного куска работы. Им пользуются `Phrase` и тесты: те идут одновременно, и общий язык менял бы чужие ответы.
    @TaskLocal public static var local: Language?

    public static var current: Language { local ?? chosen.withLock { $0 } }
    public static func use(_ language: Language) { chosen.withLock { $0 = language } }

    /// Первый знакомый язык из списка macOS. Если ни одного нет, английский: его поймут скорее.
    public static func preferred(_ system: [String] = Locale.preferredLanguages) -> Language {
        system.lazy.compactMap(Language.init(system:)).first ?? .en
    }

    /// `ru-CH` -> `.ru`.
    private init?(system: String) { self.init(rawValue: String(system.prefix { $0 != "-" && $0 != "_" })) }

    /// Запоминает выбор там же, где его хранят «Системные настройки» > «Язык и регион» > «Приложения»: две настройки не спорят.
    public func save(to preferences: UserDefaults = .standard, system: [String] = Locale.preferredLanguages) {
        let mine = system.first { Language(system: $0) == self } ?? rawValue
        preferences.set([mine] + system.filter { Language(system: $0) != self }, forKey: "AppleLanguages")
    }

    public var title: String { self == .ru ? "Русский" : "English" }
}

/// Обе надписи стоят рядом, поэтому перевод нельзя забыть или потерять.
public func tr(_ ru: @autoclosure () -> String, _ en: @autoclosure () -> String) -> String {
    Language.current == .ru ? ru() : en()
}

/// Сообщение, которое остаётся на экране: после смены языка оно меняется вместе с остальным.
public struct Phrase: Equatable, Sendable {
    private let ru, en: String
    public init(_ text: () -> String) {
        ru = Language.$local.withValue(.ru, operation: text)
        en = Language.$local.withValue(.en, operation: text)
    }
    public var text: String { tr(ru, en) }
}
