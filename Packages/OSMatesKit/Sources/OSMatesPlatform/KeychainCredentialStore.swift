import Foundation
import OSMatesApplication
import OSMatesDomain
import Security

// Each credential one generic password in the user's keychain: the value as its secret, the definition as JSON in its
// generic attribute, its identifier as the account (ADR-0160). The login keychain may ignore a query's attributes
// (2026-11-04), so every item is found by its attributes first and then read, changed or deleted by reference alone.
public struct KeychainCredentialStore: CredentialStore {
    private let service: String

    public init(service: String = KeychainCredentialAttributes.service) {
        self.service = service
    }

    public func definitions() async throws -> [CredentialDefinition] {
        try items().compactMap { KeychainCredentialAttributes.definition(from: $0, service: service) }
    }

    public func save(_ definition: CredentialDefinition, value: Data?) async throws {
        if let item = try reference(of: definition.id) {
            let changes = try KeychainCredentialAttributes.update(definition, value: value)
            let query = KeychainCredentialAttributes.byReference(item)
            try check(SecItemUpdate(query as CFDictionary, changes as CFDictionary))
            return
        }
        guard let value else { throw KeychainCredentialError.missing(definition.id) }
        let attributes = try KeychainCredentialAttributes.addition(definition, value: value, service: service)
        try check(SecItemAdd(attributes as CFDictionary, nil))
    }

    public func value(of credential: CredentialID) async throws -> Data? {
        guard let item = try reference(of: credential) else { return nil }
        var result: CFTypeRef?
        let status = SecItemCopyMatching(KeychainCredentialAttributes.reading(item) as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try check(status)
        return KeychainCredentialAttributes.value(
            from: result as? [CFString: Any] ?? [:], service: service, account: credential.description)
    }

    public func remove(_ credential: CredentialID) async throws {
        for item in KeychainCredentialAttributes.owned(try items(), service: service, account: credential.description) {
            let deleted = SecItemDelete(KeychainCredentialAttributes.byReference(item) as CFDictionary)
            if deleted != errSecItemNotFound {
                try check(deleted)
            }
        }
    }

    private func reference(of credential: CredentialID) throws -> AnyObject? {
        KeychainCredentialAttributes.owned(try items(), service: service, account: credential.description).first
    }

    // Attributes and references, never data.
    private func items() throws -> [[CFString: Any]] {
        var found: CFTypeRef?
        let status = SecItemCopyMatching(KeychainCredentialAttributes.listing(service: service) as CFDictionary, &found)
        if status == errSecItemNotFound { return [] }
        try check(status)
        return found as? [[CFString: Any]] ?? []
    }

    private func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else {
            throw KeychainError(status: status, message: SecCopyErrorMessageString(status, nil) as String? ?? "")
        }
    }
}

// What KeychainCredentialStore asks the keychain and reads from its answers, apart from any keychain.
public enum KeychainCredentialAttributes {
    public static let service = "com.osmates.OSMates.credential"

    // Every item of the service, by its attributes and reference; no data, so listing reads no value.
    static func listing(service: String) -> [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecReturnAttributes: true,
            kSecReturnRef: true, kSecMatchLimit: kSecMatchLimitAll,
        ]
    }

    static func addition(_ definition: CredentialDefinition, value: Data, service: String) throws -> [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword, kSecAttrService: service,
            kSecAttrAccount: definition.id.description, kSecAttrLabel: label(of: definition),
            kSecAttrDescription: "OSMates credential", kSecAttrGeneric: try encoded(definition), kSecValueData: value,
        ]
    }

    // The value only when a new one is given.
    static func update(_ definition: CredentialDefinition, value: Data?) throws -> [CFString: Any] {
        var changes: [CFString: Any] = [kSecAttrLabel: label(of: definition), kSecAttrGeneric: try encoded(definition)]
        if let value {
            changes[kSecValueData] = value
        }
        return changes
    }

    // The item's data with its attributes, which say whose it is.
    static func reading(_ item: AnyObject) -> [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword, kSecValueRef: item, kSecReturnData: true, kSecReturnAttributes: true,
            kSecMatchLimit: kSecMatchLimitOne,
        ]
    }

    // Nil unless the answer is the item of this service and account.
    static func value(from answer: [CFString: Any], service: String, account: String) -> Data? {
        guard answer[kSecAttrService] as? String == service, answer[kSecAttrAccount] as? String == account else {
            return nil
        }
        return answer[kSecValueData] as? Data
    }

    // One item by its reference, with no class and no attribute to widen the match.
    static func byReference(_ item: AnyObject) -> [CFString: Any] {
        [kSecValueRef: item]
    }

    // The references of the items whose service and account are these.
    static func owned(_ items: [[CFString: Any]], service: String, account: String) -> [AnyObject] {
        items.compactMap { item in
            guard item[kSecAttrService] as? String == service, item[kSecAttrAccount] as? String == account,
                let reference = item[kSecValueRef]
            else { return nil }
            return reference as AnyObject
        }
    }

    // An item of the service whose definition reads and names its own account; nil for anything else.
    static func definition(from item: [CFString: Any], service: String) -> CredentialDefinition? {
        guard item[kSecAttrService] as? String == service, let account = item[kSecAttrAccount] as? String,
            let generic = item[kSecAttrGeneric] as? Data,
            let definition = try? decoder.decode(CredentialDefinition.self, from: generic),
            definition.id.description == account, (try? definition.validate()) != nil
        else { return nil }
        return definition
    }

    static func label(of definition: CredentialDefinition) -> String {
        "OSMates credential \(definition.name)"
    }

    static func encoded(_ definition: CredentialDefinition) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(definition)
    }

    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

public enum KeychainCredentialError: Error, CustomStringConvertible {
    case missing(CredentialID)

    public var description: String {
        switch self {
        case .missing(let credential): "The keychain has no item for credential \(credential)."
        }
    }
}
