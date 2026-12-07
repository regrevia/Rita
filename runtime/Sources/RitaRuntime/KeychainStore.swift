import Foundation
import Security

public enum SecretStoreError: Error, LocalizedError, Sendable {
    case encodingFailed
    case keychainFailure(OSStatus)

    public var errorDescription: String? {
        switch self {
        case .encodingFailed:
            return "Failed to UTF-8 encode secret"
        case .keychainFailure(let status):
            return "macOS Keychain error (OSStatus \(status))"
        }
    }
}

public protocol SecretStore: Sendable {
    func setSecret(_ secret: String, account: String) async throws
    func getSecret(account: String) async throws -> String?
    func deleteSecret(account: String) async throws
}

/// Native macOS Keychain secret store pinned to service `app.rita.desktop`.
public actor MacOSKeychainStore: SecretStore {
    public let service: String

    public init(service: String = "app.rita.desktop") {
        self.service = service
    }

    public func setSecret(_ secret: String, account: String) throws {
        guard let data = secret.data(using: .utf8) else {
            throw SecretStoreError.encodingFailed
        }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]

        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw SecretStoreError.keychainFailure(addStatus)
            }
            return
        }
        throw SecretStoreError.keychainFailure(updateStatus)
    }

    public func getSecret(account: String) throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess, let data = result as? Data else {
            throw SecretStoreError.keychainFailure(status)
        }
        return String(data: data, encoding: .utf8)
    }

    public func deleteSecret(account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw SecretStoreError.keychainFailure(status)
        }
    }
}

/// Ephemeral in-memory secret store for isolated unit tests.
public actor InMemorySecretStore: SecretStore {
    private var storage: [String: String] = [:]

    public init() {}

    public func setSecret(_ secret: String, account: String) {
        storage[account] = secret
    }

    public func getSecret(account: String) -> String? {
        storage[account]
    }

    public func deleteSecret(account: String) {
        storage.removeValue(forKey: account)
    }
}
