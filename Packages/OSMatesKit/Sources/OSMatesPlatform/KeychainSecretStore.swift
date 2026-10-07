import Foundation
import OSMatesApplication
import Security

// Generic passwords in the user's keychain, under one service.
public struct KeychainSecretStore: SecretStore {
    private let service: String

    public init(service: String = "com.osmates.OSMates.guest-password") {
        self.service = service
    }

    public func store(_ secret: String, for key: String) throws {
        try removeSecret(for: key)
        let attributes: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: key,
            kSecValueData: Data(secret.utf8),
        ]
        try check(SecItemAdd(attributes as CFDictionary, nil))
    }

    public func secret(for key: String) throws -> String? {
        var query = self.query(for: key)
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try check(status)
        guard let data = result as? Data else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    public func removeSecret(for key: String) throws {
        let status = SecItemDelete(query(for: key) as CFDictionary)
        if status != errSecItemNotFound {
            try check(status)
        }
    }

    private func query(for key: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: key]
    }

    private func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else {
            throw KeychainError(status: status, message: SecCopyErrorMessageString(status, nil) as String? ?? "")
        }
    }
}

public struct KeychainError: Error, CustomStringConvertible {
    public var status: OSStatus
    public var message: String

    public var description: String {
        "The keychain refused the request (\(status)): \(message)"
    }
}
