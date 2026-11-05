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

    // The login keychain may ignore a query's attributes (2026-11-04), so a delete goes by reference alone.
    public func removeSecret(for key: String) throws {
        var query = self.query(for: key)
        query[kSecReturnRef] = true
        query[kSecReturnAttributes] = true
        query[kSecMatchLimit] = kSecMatchLimitAll
        var found: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &found)
        if status == errSecItemNotFound { return }
        try check(status)
        for item in Self.owned(found as? [[CFString: Any]] ?? [], service: service, key: key) {
            let deleted = SecItemDelete(Self.deletion(of: item) as CFDictionary)
            if deleted != errSecItemNotFound {
                try check(deleted)
            }
        }
    }

    // The references of the items whose service and account are these; only a password has both.
    static func owned(_ items: [[CFString: Any]], service: String, key: String) -> [AnyObject] {
        items.compactMap { item in
            guard item[kSecAttrService] as? String == service, item[kSecAttrAccount] as? String == key,
                let reference = item[kSecValueRef]
            else { return nil }
            return reference as AnyObject
        }
    }

    // One item by its reference, with no class and no attribute to widen the match.
    static func deletion(of item: AnyObject) -> [CFString: Any] {
        [kSecValueRef: item]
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
