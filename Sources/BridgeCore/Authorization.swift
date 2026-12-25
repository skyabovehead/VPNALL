import Foundation
import GuardCore
import Security

public enum AuthorizationVerdict: Sendable { case granted, denied, rightMissing }

public protocol AuthorizationChecking: Sendable {
    func check(_ externalForm: Data) -> AuthorizationVerdict
}

/// Просит macOS подтвердить право паролем администратора. Окно показывает система, пароль не проходит ни через приложение, ни через мост.
public struct SystemAuthorization: AuthorizationChecking {
    public init() {}

    public func check(_ externalForm: Data) -> AuthorizationVerdict {
        var definition: CFDictionary?
        guard AuthorizationRightGet(BridgeProtocol.rightName, &definition) == errAuthorizationSuccess,
              let rule = definition as? [String: Any], Self.isStrict(rule) else { return .rightMissing }
        guard externalForm.count == MemoryLayout<AuthorizationExternalForm>.size else { return .denied }
        var form = AuthorizationExternalForm()
        withUnsafeMutableBytes(of: &form) { $0.copyBytes(from: externalForm) }
        var reference: AuthorizationRef?
        guard AuthorizationCreateFromExternalForm(&form, &reference) == errAuthorizationSuccess, let reference else { return .denied }
        defer { AuthorizationFree(reference, []) }
        let status = BridgeProtocol.rightName.withCString { name in
            var item = AuthorizationItem(name: name, valueLength: 0, value: nil, flags: 0)
            return withUnsafeMutablePointer(to: &item) { pointer in
                var rights = AuthorizationRights(count: 1, items: pointer)
                return AuthorizationCopyRights(reference, &rights, nil, [.extendRights, .interactionAllowed], nil)
            }
        }
        return status == errAuthorizationSuccess ? .granted : .denied
    }

    /// Без своего определения macOS взяла бы правило по умолчанию: оно 5 минут помнит пароль и делит его
    /// между программами, так что после одного подтверждения защиту мог бы снять любой процесс.
    static func isStrict(_ rule: [String: Any]) -> Bool {
        rule["class"] as? String == "user"
            && rule["group"] as? String == "admin"
            && rule["authenticate-user"] as? Bool == true
            && rule["allow-root"] as? Bool == false
            && rule["shared"] as? Bool == false
            // Иначе хватило бы пароля того, кто вошёл, даже не администратора.
            && rule["session-owner"] as? Bool != true
            && rule["timeout"] as? Int == 0
    }
}

public enum PeerPolicy {
    /// root и члены группы admin, то есть те, кто и так может выполнить sudo.
    public static func isAdministrator(_ uid: uid_t) -> Bool {
        if uid == 0 { return true }
        guard let user = getpwuid(uid) else { return false }
        var groups = [Int32](repeating: 0, count: 256)
        var count = Int32(groups.count)
        guard getgrouplist(user.pointee.pw_name, Int32(bitPattern: user.pointee.pw_gid), &groups, &count) >= 0 else { return false }
        return groups[..<Int(count)].contains(adminGroup)
    }

    public static let adminGroup: Int32 = 80
}
