import Foundation
import OSMatesDomain

// Credentials as the app and the command line reach them: a value goes in with an add or a change and never comes
// back out (ADR-0160).
public protocol CredentialService: Sendable {
    func credentials() async throws -> [CredentialSummary]
    func addCredential(_ request: CredentialRequest, value: Data) async throws -> CredentialSummary
    // A new value with `change.value`, which a change of uses always needs.
    func changeCredential(named name: String, _ change: CredentialChange, value: Data?) async throws
        -> CredentialSummary
    // Revokes it on every machine first; the summary names the machines it was granted to.
    func removeCredential(named name: String) async throws -> CredentialSummary
    // Granting again renews the grant and keeps its placeholder.
    func grantCredential(_ request: CredentialGrantRequest) async throws -> CredentialSummary
    func revokeCredential(named name: String, from machines: CredentialRevocation) async throws -> CredentialSummary
    // Installs the authority in a running machine's trust, asking a macOS guest's administrator, or removes it once the
    // machine has no grants.
    func trustCredentialAuthority(on machine: String, remove: Bool) async throws -> GuestTrustState
}
