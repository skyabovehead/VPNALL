/// Кто может пользоваться интернетом, пока включена защита.
public enum ProfileMode: Hashable, Sendable {
    case one
    case second(String)
    case all

    /// Существование профиля и его uid проверяет vpn-guard.
    public var isValid: Bool {
        guard case let .second(name) = self else { return true }
        return name.utf8.count <= 32 && GuardStatus.isUser(name)
    }

    package var arguments: [String] {
        switch self {
        case .one: ["one"]
        case let .second(name): ["second", name]
        case .all: ["all"]
        }
    }
}
