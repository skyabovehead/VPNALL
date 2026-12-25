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
        if !status.switchedOff { notes += status.problems.map { GuardNote(kind: .problem, text: $0.capitalizedFirst) } }
        if !status.disabledServices.isEmpty {
            notes.append(GuardNote(kind: .barrier, text: "Сеть выключена запасным барьером: \(status.disabledServices.joined(separator: ", "))"))
        }
        // Пока на экране другой профиль, важно, вышел ли защищённый: иначе интернета здесь не будет.
        if let user = status.guardedUser, user != status.consoleUser, let session = status.guardedSession, session != "вышел полностью" {
            notes.append(GuardNote(kind: .session, text: "Профиль \(user): \(session)"))
        }
        notes += status.warnings.compactMap { warning in
            // В защищённом профиле это не неисправность, а сведение о соседнем.
            if let match = warning.wholeMatch(of: /быстрое переключение включено, у (.+) сети не будет/) {
                // Без защиты интернет открыт всем, и строка была бы неправдой.
                if status.switchedOff { return nil }
                return GuardNote(kind: status.consoleUser == status.guardedUser || status.guardedUser == nil ? .hint : .warning,
                                 text: "У \(match.1) интернета не будет, пока включено быстрое переключение пользователей.")
            }
            return GuardNote(kind: .warning, text: warning.capitalizedFirst)
        }
        if let trial = status.trial { notes.append(GuardNote(kind: .trial, text: trial)) }
        if status.server != nil, status.otherServers.isEmpty {
            notes.append(GuardNote(kind: .hint, text: "Чтобы менять страну, добавь файлы Proton в Терминале командой add\u{2011}server, см. README."))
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
