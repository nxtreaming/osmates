import Foundation
import OSMatesDomain

// Every request throws, since over XPC it may not reach osmatesd.
public protocol AccountService: Sendable {
    // Memory and disk only.
    func accountStatus() async throws -> AccountStatus
    func beginBrowserSignIn() async throws -> AccountBrowserSignIn
    func finishBrowserSignIn(_ flow: AccountFlowID, callback: URL) async throws -> AccountStatus
    func beginDeviceCode() async throws -> AccountDeviceCode
    // Only watches the flow osmatesd polls, so a wait cut short ends nothing.
    func deviceCodeOutcome(_ flow: AccountFlowID, waitingUpTo: Duration) async throws -> AccountDeviceCodeOutcome
    func cancelSignIn(_ flow: AccountFlowID) async throws
    // A revoke that fails is the status's `revokeFailed`, so a Mac offline still signs out.
    func signOut(removingThisMac: Bool) async throws -> AccountStatus
    func macs() async throws -> [AccountMac]
    func removeMac(_ id: AccountMacID) async throws
    func refresh() async throws -> AccountStatus
    func importFile(_ file: Data) async throws -> AccountStatus
}

// The official app's account, which also decides the edition.
public protocol OfficialAccount: EditionSource, AccountService {
    // Yields each time the entitlement changed.
    var changes: AsyncStream<Void> { get }
}

// A quiet store reads a skipped item as nil, so a caller that knows it stored one takes nil as locked.
public protocol ReplaceableSecretStore: SecretStore {
    func replaceSecret(_ secret: String, for key: String) throws
}

// The keychain holds the secret but won't give it or change it without asking the person.
public struct SecretLocked: Error, Hashable, Sendable, CustomStringConvertible {
    public var key: String

    public init(key: String) {
        self.key = key
    }

    public var description: String {
        "The login keychain is locked, or would have to ask before it gives \(key)."
    }
}

// What osmatesd hands the official app's account client.
public struct AccountContext: Sendable {
    public var build: EditionBuild
    // KeychainSecretStore(service: "com.osmates.OSMates.account", quiet: true) in osmatesd.
    public var secrets: any ReplaceableSecretStore
    public var machine: any HostIdentity
    // ~/Library/Application Support/OSMates/Account, 0700.
    public var directory: URL
    public var now: @Sendable () -> Date
    public var log: @Sendable (String) -> Void
    // Builds and keeps a Mac's report to its team, which the account only carries (ADR-0239).
    public var teamReports: (any TeamMacReporting)?

    public init(
        build: EditionBuild, secrets: any ReplaceableSecretStore, machine: any HostIdentity, directory: URL,
        now: @escaping @Sendable () -> Date = { .now }, log: @escaping @Sendable (String) -> Void = { _ in },
        teamReports: (any TeamMacReporting)? = nil
    ) {
        self.build = build
        self.secrets = secrets
        self.machine = machine
        self.directory = directory
        self.now = now
        self.log = log
        self.teamReports = teamReports
    }
}
