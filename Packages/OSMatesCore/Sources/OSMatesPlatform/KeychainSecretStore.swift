import Foundation
import OSMatesApplication
import Security

// The login keychain may ignore a query's attributes (2026-11-04), so items are used by reference alone.
public struct KeychainSecretStore: ReplaceableSecretStore {
    private let service: String
    private let quiet: Bool

    // Quiet: no dialog; a skipped item reads as nil, and one it can't read or replace throws SecretLocked.
    public init(service: String = "com.osmates.OSMates.guest-password", quiet: Bool = false) {
        self.service = service
        self.quiet = quiet
    }

    public func store(_ secret: String, for key: String) throws {
        try removeSecret(for: key)
        try check(SecItemAdd(Self.addition(Data(secret.utf8), service: service, key: key) as CFDictionary, nil), key)
    }

    public func replaceSecret(_ secret: String, for key: String) throws {
        let data = Data(secret.utf8)
        if let item = try items(for: key).first {
            try check(SecItemUpdate(Self.byReference(item) as CFDictionary, Self.change(to: data) as CFDictionary), key)
            return
        }
        let added = SecItemAdd(Self.addition(data, service: service, key: key) as CFDictionary, nil)
        // The search saw none, so the keychain holds one it skipped rather than ask.
        if added == errSecDuplicateItem {
            throw SecretLocked(key: key)
        }
        try check(added, key)
    }

    public func secret(for key: String) throws -> String? {
        guard let item = try items(for: key).first else { return nil }
        var answer: CFTypeRef?
        let status = SecItemCopyMatching(Self.reading(item, quiet: quiet) as CFDictionary, &answer)
        if status == errSecItemNotFound {
            // The search found it, so a quiet read that doesn't skipped it rather than ask.
            if quiet { throw SecretLocked(key: key) }
            return nil
        }
        try check(status, key)
        return Self.value(from: answer as? [CFString: Any] ?? [:], service: service, key: key).map {
            String(decoding: $0, as: UTF8.self)
        }
    }

    public func removeSecret(for key: String) throws {
        for item in try items(for: key) {
            let deleted = SecItemDelete(Self.byReference(item) as CFDictionary)
            if deleted != errSecItemNotFound {
                try check(deleted, key)
            }
        }
    }

    // References and attributes, never data.
    private func items(for key: String) throws -> [AnyObject] {
        var found: CFTypeRef?
        let status = SecItemCopyMatching(Self.search(service: service, key: key, quiet: quiet) as CFDictionary, &found)
        if status == errSecItemNotFound { return [] }
        try check(status, key)
        return Self.owned(found as? [[CFString: Any]] ?? [], service: service, key: key)
    }

    static func search(service: String, key: String, quiet: Bool) -> [CFString: Any] {
        var query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: key, kSecReturnRef: true,
            kSecReturnAttributes: true, kSecMatchLimit: kSecMatchLimitAll,
        ]
        if quiet {
            query[kSecUseAuthenticationUI] = kSecUseAuthenticationUISkip
        }
        return query
    }

    // The item's data with the attributes that say whose it is.
    static func reading(_ item: AnyObject, quiet: Bool) -> [CFString: Any] {
        var query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword, kSecValueRef: item, kSecReturnData: true, kSecReturnAttributes: true,
            kSecMatchLimit: kSecMatchLimitOne,
        ]
        if quiet {
            query[kSecUseAuthenticationUI] = kSecUseAuthenticationUISkip
        }
        return query
    }

    static func value(from answer: [CFString: Any], service: String, key: String) -> Data? {
        guard answer[kSecAttrService] as? String == service, answer[kSecAttrAccount] as? String == key else {
            return nil
        }
        return answer[kSecValueData] as? Data
    }

    static func addition(_ data: Data, service: String, key: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: key, kSecValueData: data]
    }

    // The data alone, so the item keeps its attributes and access list.
    static func change(to data: Data) -> [CFString: Any] {
        [kSecValueData: data]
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
    static func byReference(_ item: AnyObject) -> [CFString: Any] {
        [kSecValueRef: item]
    }

    private func check(_ status: OSStatus, _ key: String) throws {
        if status == errSecInteractionNotAllowed {
            throw SecretLocked(key: key)
        }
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
