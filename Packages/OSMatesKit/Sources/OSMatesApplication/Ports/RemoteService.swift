import Foundation
import OSMatesDomain

// Remote as the app and the command line reach it (ADR-0150).
public protocol RemoteService: Sendable {
    func remoteStatus() async throws -> RemoteStatus
    func setRemoteSettings(_ settings: RemoteSettings) async throws -> RemoteStatus
    func remoteTokens() async throws -> [RemoteToken]
    // The secret is in the answer and nowhere else.
    func createRemoteToken(_ request: RemoteTokenRequest) async throws -> RemoteTokenCreated
    // By id or name; the token's sessions end with it.
    func revokeRemoteToken(_ name: String) async throws
    func remoteConnections() async throws -> [RemoteConnection]
}

// What osmates-remoted asks of osmatesd on its own session, besides the agent sessions it opens (ADR-0150 point 3).
public protocol RemoteHelperService: Sendable {
    // At the helper's start: the settings and the sessions it may take back.
    func helperHello() async throws -> RemoteHelperState
    // The state once its sequence is past `after`, waiting up to `wait`.
    func helperState(after sequence: UInt64?, waiting wait: Duration) async throws -> RemoteHelperState
    // Goes through the update's bootstrap, which an osmatesd of any build reads (ADR-0093 point 15).
    func handOff(_ sessions: [RemoteDetachedSession]) async throws
    // An older client's DELETE, or a session idle 30 minutes.
    func endRemoteSession(_ id: RemoteSessionID) async throws
    // Refuses a token as opening a session would, for a request whose session is gone.
    func checkRemoteToken(_ token: RemoteTokenDigest) async throws
}

// Where osmatesd keeps Remote's settings and the digests of the person's tokens.
public protocol RemoteStore: Sendable {
    // Off when nothing was stored yet.
    func loadSettings() throws -> RemoteSettings
    func saveSettings(_ settings: RemoteSettings) throws
    // Empty when nothing was stored yet.
    func loadTokens() throws -> RemoteTokenBook
    func saveTokens(_ book: RemoteTokenBook) throws
}

// osmates-remoted exits when nothing is on, and launchd starts it again for a message on its own Mach service.
public protocol RemoteHelperLauncher: Sendable {
    func wake() async
}
