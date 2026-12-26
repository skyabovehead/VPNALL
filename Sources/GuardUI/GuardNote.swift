import GuardCore
import SwiftUI

/// Строка о том, что требует внимания.
public struct GuardNote: Hashable, Sendable {
    public enum Kind: Hashable, Sendable { case problem, warning, barrier, session, trial, hint }
    public let kind: Kind
    public let text: String
    /// Команда для Терминала: показывается отдельно и копируется целиком.
    public var command: String?

    var symbol: String {
        switch kind {
        case .problem: "xmark.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .barrier: "wifi.slash"
        case .session: "person.crop.circle.badge.clock"
        case .trial: "clock"
        case .hint: "info.circle"
        }
    }
    var color: Color {
        switch kind {
        case .problem: .red
        case .warning: .orange
        case .barrier, .session, .trial, .hint: .secondary
        }
    }
}

extension GuardUIState {
    public var notes: [GuardNote] {
        guard running == nil else { return [] }
        if let refreshError { return refreshError.hint.map { [Self.hint($0)] } ?? [] }
        guard let status else { return [] }
        var notes: [GuardNote] = []
        // Когда защита просто выключена, эти строки повторили бы заголовок.
        // О незаконченной смене профилей заголовок говорит, только если её можно закончить отсюда. Чужие проблемы не прячем никогда.
        notes += status.otherProblems.map { GuardNote(kind: .problem, text: ScriptText.message($0).capitalizedFirst) }
        if status.profilesUnfinished, !needsProfiles {
            notes.append(GuardNote(kind: .problem, text: tr("Смена профилей не закончена. Когда защита заработает, выбери вариант ещё раз: «Настройки» > «Профили».",
                                                            "The account change did not finish. Once the protection works, choose an option again: Settings > Accounts.")))
        }
        if !status.disabledServices.isEmpty {
            notes.append(GuardNote(kind: .barrier, text: tr("Защита отключила сетевые службы: ", "The protection turned off network services: ")
                + status.disabledServices.joined(separator: ", ")))
        }
        // Пока на экране другой профиль, важно, вышел ли защищённый: иначе интернета здесь не будет.
        if let user = status.guardedUser, user != status.consoleUser, let session = status.guardedSession, session != "вышел полностью" {
            notes.append(GuardNote(kind: .session, text: tr("Профиль \(user): \(session)", "Account \(user): \(ScriptText.message(session))")))
        }
        notes += status.warnings.compactMap { warning in
            // В защищённом профиле это не неисправность, а сведение о соседнем.
            if let match = warning.wholeMatch(of: /быстрое переключение включено, у (.+) сети не будет/) {
                // Без защиты интернет открыт всем, и строка была бы неправдой.
                if status.switchedOff { return nil }
                return GuardNote(kind: status.consoleUser == status.guardedUser || status.guardedUser == nil ? .hint : .warning,
                                 text: tr("У \(match.1) интернета не будет, пока включено быстрое переключение пользователей. Как исправить: «Настройки» > «Профили».",
                                          "\(match.1) will have no internet while fast user switching is on. To fix it: Settings > Accounts."))
            }
            if status.secondUserMissing, warning.contains(" нет в macOS, ") {
                return GuardNote(kind: .warning, text: tr("Не нахожу профиль \(status.secondUser ?? "") на этом Mac. Если ты его удалил, выбери другой вариант: «Настройки» > «Профили».",
                                                          "Account \(status.secondUser ?? "") cannot be found on this Mac. If you deleted it, choose another option: Settings > Accounts."))
            }
            return GuardNote(kind: .warning, text: ScriptText.message(warning).capitalizedFirst)
        }
        // После срока то же самое говорит заголовок.
        if let trial = status.trial, !isTrialOver { notes.append(GuardNote(kind: .trial, text: ScriptText.message(trial))) }
        if status.server != nil, status.otherServers.isEmpty {
            notes.append(GuardNote(kind: .hint, text: tr("Чтобы менять страну, добавь ещё серверы: «Настройки» > «VPN».",
                                                         "To change countries, add more servers: Settings > VPN.")))
        }
        return notes
    }

    private static func hint(_ text: String) -> GuardNote {
        guard let start = text.range(of: "sudo ") else { return GuardNote(kind: .hint, text: text) }
        return GuardNote(kind: .hint, text: text[..<start.lowerBound].trimmingCharacters(in: .whitespaces), command: String(text[start.lowerBound...]))
    }

    /// Весь список для выбора, с нынешним сервером.
    public var allServers: [ServerName] {
        (switchableServers + [status?.server].compactMap { $0 }).sorted { ($0.place, $0.text) < ($1.place, $1.text) }
    }
}

extension String {
    /// Сообщения vpn-guard.sh пишутся со строчной буквы.
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
