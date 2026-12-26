import Foundation
import Security

/// Прокси из списка владельца.
public struct SavedProxy: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let kind: ProxySettings.Kind
    public let host: String
    public let port: UInt16
    public let user: String
    /// nil: пароль не просили запоминать, и после запуска приложения его нужно ввести снова.
    public private(set) var password: String?
    public let remembersPassword: Bool

    public init(id: UUID = UUID(), _ settings: ProxySettings, remembersPassword: Bool) {
        (self.id, kind, host, port) = (id, settings.kind, settings.host, settings.port)
        (user, password, self.remembersPassword) = (settings.user, settings.password, remembersPassword)
    }

    public var settings: ProxySettings? { password.flatMap(settings(password:)) }
    public var address: String { "\(host):\(port)" }

    private func settings(password: String) -> ProxySettings? {
        try? ProxySettings(kind: kind, host: host, port: String(port), user: user, password: password)
    }

    /// Каким прокси попадает на диск.
    var onDisk: SavedProxy {
        var copy = self
        if !remembersPassword, !user.isEmpty { copy.password = nil }
        return copy
    }
    /// Файл могли изменить снаружи: проверяем запись, как введённую руками.
    var isValid: Bool { settings(password: password ?? "x") != nil }
}

public protocol ProxyStoring: Sendable {
    func load() throws -> [SavedProxy]
    func save(_ proxies: [SavedProxy]) throws
}

/// Список прокси в папке пользователя, открыт только ему. Пароль туда попадает, лишь если владелец сам попросил запомнить.
/// В журнал, мост и vpn-guard список не попадает.
public struct ProxyFile: ProxyStoring {
    private let url: URL

    public init(_ url: URL = .applicationSupportDirectory.appending(path: "VPNALL/proxies.json")) { self.url = url }

    public func load() throws -> [SavedProxy] {
        do { return try JSONDecoder().decode([SavedProxy].self, from: Data(contentsOf: url)).filter(\.isValid) }
        catch CocoaError.fileReadNoSuchFile { return [] }
    }

    public func save(_ proxies: [SavedProxy]) throws {
        let data = try JSONEncoder().encode(proxies.map(\.onDisk)), files = FileManager.default
        try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // Сначала полная копия рядом, закрытая от других с первого байта, потом замена: половины списка не бывает.
        var new = url.appendingPathExtension("new")
        try? files.removeItem(at: new)
        let file = open(new.path(percentEncoded: false), O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard file >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        do {
            let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
            try handle.write(contentsOf: data)
            try handle.close()
            // Паролям не место в резервных копиях.
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try new.setResourceValues(values)
            guard rename(new.path(percentEncoded: false), url.path(percentEncoded: false)) == 0 else { throw CocoaError(.fileWriteUnknown) }
        } catch {
            try? files.removeItem(at: new)
            throw error
        }
    }
}

/// До версии 0.4.0 единственный прокси лежал в Связке ключей. Отсюда он переносится в список, а запись удаляется.
public protocol OldProxyStoring: Sendable {
    func load() throws -> ProxySettings?
    func delete() throws
}

public struct ProxyKeychain: OldProxyStoring {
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
        return try ProxySettings(kind: raw.kind, host: raw.host, port: String(raw.port), user: raw.user, password: raw.password)
    }

    public func delete() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure(status: status) }
    }
}
