import Foundation
import OSMatesDomain

// The person's credentials in the Keychain: one item each, whose secret is the value and whose attributes hold the
// definition (ADR-0160).
public protocol CredentialStore: Sendable {
    // Reads the definitions alone, never a value.
    func definitions() async throws -> [CredentialDefinition]
    // Adds the item, or replaces the definition of the one with its identifier, and its value when one is given.
    func save(_ definition: CredentialDefinition, value: Data?) async throws
    // Only osmatesd's proxy and its CI runners ask for a value; nil when the item is gone.
    func value(of credential: CredentialID) async throws -> Data?
    func remove(_ credential: CredentialID) async throws
}
