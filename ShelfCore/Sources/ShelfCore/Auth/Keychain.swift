import Foundation
import Security

public enum KeychainError: Error {
    case unexpectedStatus(OSStatus)
}

public struct Keychain: Sendable {
    public let service: String

    public init(service: String = "tv.cruzjones.spokenshelf") {
        self.service = service
    }

    public func set(_ value: String, for key: String) throws {
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var newItem = query
            newItem.merge(attributes) { _, new in new }
            let addStatus = SecItemAdd(newItem as CFDictionary, nil)
            if addStatus != errSecSuccess { throw KeychainError.unexpectedStatus(addStatus) }
            return
        }
        if status != errSecSuccess { throw KeychainError.unexpectedStatus(status) }
    }

    public func get(_ key: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public func delete(_ key: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        _ = SecItemDelete(query as CFDictionary)
    }
}

extension Keychain {
    public enum Key {
        /// Legacy non-expiring token from servers older than 2.26, or from
        /// installs that signed in before the app used refresh tokens.
        public static let token = "auth.token"
        public static let accessToken = "auth.accessToken"
        public static let refreshToken = "auth.refreshToken"
        public static let serverURL = "server.url"
        public static let username = "server.username"
        public static let password = "server.password"
        public static let localURL = "server.localURL"
        public static let customHeaders = "server.customHeaders"
        /// Set when the server ended the session (see `AuthStore.sessionEnded`).
        public static let sessionEnded = "auth.sessionEnded"
        /// "count|time" of the server's refusals of the saved password.
        public static let passwordRefused = "auth.passwordRefused"
    }
}
