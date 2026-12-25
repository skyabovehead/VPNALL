import GuardCore
import SwiftUI

/// Вид состояния. Подробнее, чем GuardIndicator: «закрыто» с работающим VPN и без интернета выглядят по-разному.
public enum GuardLook: CaseIterable, Sendable {
    case vpn, blocked, open, failed, unknown, working

    /// Значки различаются формой, а не только цветом: в строке меню цвета нет.
    public var symbolName: String {
        switch self {
        case .vpn: "checkmark.shield.fill"
        case .blocked: "lock.shield"
        case .open: "lock.open"
        case .failed: "exclamationmark.triangle.fill"
        case .unknown: "questionmark.circle"
        case .working: "arrow.triangle.2.circlepath"
        }
    }

    public var color: Color {
        switch self {
        case .vpn: .green
        case .blocked: .blue
        case .open: .orange
        case .failed: .red
        case .unknown: .gray
        case .working: .accentColor
        }
    }
}

extension GuardUIState {
    public var look: GuardLook {
        if running != nil { return .working }
        return switch indicator {
        case .closed: status?.mode == .tunnel ? .vpn : .blocked
        case .open: .open
        case .failed: .failed
        case .unknown: isChecking ? .working : .unknown
        }
    }
}
