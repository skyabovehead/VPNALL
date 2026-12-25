import Foundation
import Security

public protocol ProxyStoring: Sendable {
    func load() throws -> ProxySettings?
    func save(_ settings: ProxySettings) throws
    func delete() throws
}

/// Одна запись в Связке ключей пользователя. В файлы, журнал, мост и vpn-guard пароль не попадает.
public struct ProxyKeychain: ProxyStoring {
    public struct Failure: Error, Equatable { public let status: OSStatus }
    private let service: String

    public init(service: String = "VPNALL прокси") { self.service = service }

    private var query: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: "proxy"]
    }

    public func load() throws -> ProxySettings? {
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query.merging([kSecReturnData: true]) { $1 } as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else { throw Failure(status: status) }
        let raw = try JSONDecoder().decode(ProxySettings.self, from: data)
        // Запись могли изменить снаружи: проверяем её, как введённую руками.
        return try ProxyDraft(raw).settings()
    }

    public func save(_ settings: ProxySettings) throws {
        let data = try JSONEncoder().encode(settings)
        var status = SecItemUpdate(query as CFDictionary, [kSecValueData: data] as CFDictionary)
        if status == errSecItemNotFound { status = SecItemAdd(query.merging([kSecValueData: data]) { $1 } as CFDictionary, nil) }
        guard status == errSecSuccess else { throw Failure(status: status) }
    }

    public func delete() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure(status: status) }
    }
}
