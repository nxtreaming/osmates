import Foundation
import OSMatesDomain

// The person's credentials, checked before the Keychain keeps anything: names, hosts, places, variables and values. A
// value goes into the store and never back to a caller but osmatesd's proxy and its CI runners, which send it only to
// a host the credential names (ADR-0160, ADR-0184).
public actor CredentialLibrary {
    private let store: any CredentialStore
    private let now: @Sendable () -> Date

    public init(store: any CredentialStore, now: @escaping @Sendable () -> Date = { .now }) {
        self.store = store
        self.now = now
    }

    // By name.
    public func definitions() async throws -> [CredentialDefinition] {
        try await keychain { try await store.definitions() }.sorted { $0.name < $1.name }
    }

    public func definition(named name: String) async throws -> CredentialDefinition {
        guard let definition = try await definitions().first(where: { $0.name == name }) else {
            throw ServiceError.noSuchCredential(name)
        }
        return definition
    }

    public func definition(_ id: CredentialID) async throws -> CredentialDefinition? {
        try await definitions().first { $0.id == id }
    }

    public func add(_ request: CredentialRequest, value: Data) async throws -> CredentialDefinition {
        let definition = CredentialDefinition(
            name: request.name, uses: request.uses, variable: request.variable, createdAt: now())
        try checked {
            try definition.validate()
            try Credential.validateValue(value, for: definition.uses)
        }
        let existing = try await definitions()
        guard !existing.contains(where: { $0.name == definition.name }) else {
            throw ServiceError.credentialExists(definition.name)
        }
        try Self.checkVariable(of: definition, among: existing)
        try await keychain { try await store.save(definition, value: value) }
        return definition
    }

    // The definition before and after; a new value is checked against the uses it will have.
    public func change(named name: String, _ change: CredentialChange, value: Data?) async throws
        -> (before: CredentialDefinition, after: CredentialDefinition)
    {
        try checked { try change.validate() }
        guard change.value == (value != nil) else {
            throw ServiceError.invalidInput(
                change.value ? "The change gives no value." : "A value comes only with a change that replaces it.")
        }
        let existing = try await definitions()
        guard let before = existing.first(where: { $0.name == name }) else { throw ServiceError.noSuchCredential(name) }
        let after = change.applied(to: before, at: now())
        try checked {
            try after.validate()
            if let value {
                try Credential.validateValue(value, for: after.uses)
            }
        }
        try Self.checkVariable(of: after, among: existing)
        try await keychain { try await store.save(after, value: value) }
        return (before, after)
    }

    public func remove(_ id: CredentialID) async throws {
        try await keychain { try await store.remove(id) }
    }

    // Only osmatesd's proxy and its CI runners ask for it.
    public func value(of id: CredentialID) async throws -> Data? {
        try await keychain { try await store.value(of: id) }
    }

    // Two credentials under one variable would hide one from the guest; Windows compares names without case.
    private static func checkVariable(of definition: CredentialDefinition, among existing: [CredentialDefinition])
        throws
    {
        guard let variable = definition.variable?.uppercased(),
            let other = existing.first(where: { $0.id != definition.id && $0.variable?.uppercased() == variable })
        else { return }
        throw ServiceError.invalidCredential(
            "\(definition.variable ?? variable) is the variable of credential \"\(other.name)\" already.")
    }

    private func checked(_ body: () throws -> Void) throws {
        do {
            try body()
        } catch let error as CredentialError {
            throw ServiceError.invalidCredential(error.description)
        }
    }

    private func keychain<Result: Sendable>(_ body: () async throws -> Result) async throws -> Result {
        do {
            return try await body()
        } catch let error as ServiceError {
            throw error
        } catch {
            throw ServiceError.credentialKeychainFailed(String(describing: error))
        }
    }
}
