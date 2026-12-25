import Foundation
import Security

/// Where a device credential is kept. The Keychain store is the real one; the
/// in-memory store exists for previews and tests.
public protocol CredentialStore: Sendable {
    func load() throws -> DeviceCredential?
    func save(_ credential: DeviceCredential) throws
    func remove() throws
}

public struct KeychainError: Error, Equatable, Sendable {
    public let status: Int32
}

/// One generic-password item in the Keychain, never in iCloud Keychain.
///
/// On iOS it is in the data protection keychain, shared with the app's
/// extensions through the access group, readable after the first unlock so a
/// capture queued from the Lock Screen can be sent, and excluded from backups.
/// On macOS it is in the login keychain, readable by the app that wrote it:
/// the data protection keychain there needs a provisioned entitlement that a
/// Developer ID or ad-hoc build does not carry.
struct KeychainItem: Sendable {
    let service: String
    let accessGroup: String?

    private var query: [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "device",
            kSecAttrSynchronizable as String: false,
        ]
        #if !os(macOS)
        query[kSecUseDataProtectionKeychain as String] = true
        if let accessGroup { query[kSecAttrAccessGroup as String] = accessGroup }
        #endif
        return query
    }

    func load() throws -> Data? {
        var query = query
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else { throw KeychainError(status: status) }
        return data
    }

    func save(_ data: Data) throws {
        var attributes: [String: Any] = [kSecValueData as String: data]
        #if !os(macOS)
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        #endif
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(attributes) { $1 } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }

    func remove() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
    }
}

/// The token credential in its Keychain item (see `KeychainItem`).
public struct KeychainCredentialStore: CredentialStore {
    public let service: String
    public let accessGroup: String?

    public init(service: String = "humanware.capture-credential", accessGroup: String? = nil) {
        self.service = service
        self.accessGroup = accessGroup
    }

    private var item: KeychainItem { KeychainItem(service: service, accessGroup: accessGroup) }

    public func load() throws -> DeviceCredential? {
        try item.load().map { try JSONDecoder().decode(DeviceCredential.self, from: $0) }
    }

    public func save(_ credential: DeviceCredential) throws { try item.save(try JSONEncoder().encode(credential)) }

    public func remove() throws { try item.remove() }
}

public final class MemoryCredentialStore: CredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private var credential: DeviceCredential?

    public init(_ credential: DeviceCredential? = nil) { self.credential = credential }
    public func load() -> DeviceCredential? { lock.withLock { credential } }
    public func save(_ credential: DeviceCredential) { lock.withLock { self.credential = credential } }
    public func remove() { lock.withLock { credential = nil } }
}

/// Reads the credential at send time, so enrolling or revoking takes effect on
/// the next attempt without rebuilding the queue.
public struct StoredCredentials: CaptureCredentialProvider {
    public let store: any CredentialStore

    public init(store: any CredentialStore) { self.store = store }

    public func headers() async throws -> [String: String] {
        guard let credential = try store.load() else { throw CaptureError.notEnrolled }
        return credential.headers
    }
}
