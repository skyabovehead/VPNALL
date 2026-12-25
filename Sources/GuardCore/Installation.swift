import Foundation

public enum InstallationState: Equatable, Sendable {
    case notInstalled
    /// vpn-guard есть, моста нет: состояние прочитать нечем.
    case bridgeMissing
    case ready
}

/// Смотрит только, существуют ли файлы. Содержимое закрыто от обычного пользователя, и это правильно.
public struct InstallationProbe: Sendable {
    public static let guardDirectory = "/Library/Application Support/vpn-guard"
    public static let guardPlist = "/Library/LaunchDaemons/local.vpn-guard.plist"
    public static let watchdogPlist = "/Library/LaunchDaemons/local.vpn-guard-watchdog.plist"

    private let exists: @Sendable (String) -> Bool

    public init(exists: @escaping @Sendable (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) {
        self.exists = exists
    }

    public var state: InstallationState {
        guard exists(Self.guardDirectory) || exists(Self.guardPlist) else { return .notInstalled }
        return exists(BridgeProtocol.socketPath) ? .ready : .bridgeMissing
    }

    /// Проверки без root для вкладки «Диагностика».
    public func report() -> String {
        [("Папка vpn-guard", Self.guardDirectory), ("Служба", Self.guardPlist),
         ("Сторож", Self.watchdogPlist), ("Сокет моста", BridgeProtocol.socketPath)]
            .map { "\(exists($0.1) ? "есть" : "НЕТ ")  \($0.0): \($0.1)" }
            .joined(separator: "\n")
    }
}
