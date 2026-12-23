import Foundation
import Security

nonisolated enum KeychainError: Error {
    case unexpectedStatus(OSStatus)
    case stringEncoding
}

/// Stands in for the keychain while testing, so tests never read or replace a real account.
private nonisolated final class EphemeralKeychain: @unchecked Sendable {
    /// Present only under XCTest or when a developer asks for a throwaway session.
    static let current: EphemeralKeychain? = {
        let environment = ProcessInfo.processInfo.environment
        return environment["XCTestConfigurationFilePath"] != nil
            || environment["WALLPAPER_SILICON_EPHEMERAL_KEYCHAIN"] != nil ? EphemeralKeychain() : nil
    }()

    private let lock = NSLock()
    private var items: [String: Data] = [:]

    subscript(service: String, account: String) -> Data? {
        get { lock.withLock { items["\(service)/\(account)"] } }
        set { lock.withLock { items["\(service)/\(account)"] = newValue } }
    }
}

nonisolated struct Keychain {
    static func save(service: String, account: String, data: Data) throws {
        if let ephemeral = EphemeralKeychain.current {
            ephemeral[service, account] = data
            return
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]

        // Try update first
        let attributes: [String: Any] = [kSecValueData as String: data]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)

        if status == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            status = SecItemAdd(addQuery as CFDictionary, nil)
        }

        guard status == errSecSuccess else { throw KeychainError.unexpectedStatus(status) }
    }

    static func load(service: String, account: String) -> Data? {
        if let ephemeral = EphemeralKeychain.current { return ephemeral[service, account] }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess else { return nil }
        return item as? Data
    }

    static func delete(service: String, account: String) {
        if let ephemeral = EphemeralKeychain.current {
            ephemeral[service, account] = nil
            return
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}

extension Keychain {
    static func saveString(service: String, account: String, value: String) throws {
        guard let data = value.data(using: .utf8) else { throw KeychainError.stringEncoding }
        try save(service: service, account: account, data: data)
    }

    static func loadString(service: String, account: String) -> String? {
        guard let data = load(service: service, account: account) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
