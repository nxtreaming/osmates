import Foundation
import OSMatesDomain

// Remote as the app and the command line reach it (ADR-0150, ADR-0151).
public protocol RemoteService: Sendable {
    func remoteStatus() async throws -> RemoteStatus
    func changeRemoteSettings(_ change: RemoteSettingsChange) async throws -> RemoteStatus
    func remoteTokens() async throws -> [RemoteToken]
    // The secret is in the answer and nowhere else.
    func createRemoteToken(_ request: RemoteTokenRequest) async throws -> RemoteTokenCreated
    // By id or name; the token's sessions end with it.
    func revokeRemoteToken(_ name: String) async throws
    func remoteConnections() async throws -> [RemoteConnection]
}

// The person's paired Macs: pairing on this Mac as the host, and the Macs either side keeps (ADR-0151).
public protocol RemoteDeviceService: Sendable {
    func remoteDevices() async throws -> RemoteDevices
    // Unpairing a Mac that connects here also ends its sessions, leases and its clients' grants.
    func unpairDevice(_ name: String) async throws -> DeviceReference
    // 5 minutes, one Mac at a time; opening it again while it is open keeps it.
    func openPairingWindow() async throws -> PairingStatus
    // Once its sequence is past `after`, waiting up to `wait`.
    func pairingStatus(after sequence: UInt64?, waiting wait: Duration) async throws -> PairingStatus
    // The code the other Mac shows.
    func typePairingCode(_ code: String) async throws -> PairingTyped
    func closePairingWindow() async throws
    // The helper reads this Mac's device key once with the keychain's dialog, in the person's session, and This
    // Network listens again with the same key and pairings when the person allows it.
    func allowDeviceKey() async throws -> RemoteStatus
    // A new key in place of one that is gone or refused: every paired Mac pairs again.
    func renewDeviceKey() async throws -> DeviceKeyRenewal
}

// A socket to a paired Mac through this Mac's osmates-remoted, for the app and the command line (ADR-0151 point 5).
public protocol RemoteMacConnector: Sendable {
    func connectRemoteMac(_ request: RemoteMacRequest) async throws -> (
        connection: RemoteMacConnection, socket: FileHandle
    )
}

// What osmates-remoted asks of osmatesd on its own session, besides the agent sessions it opens (ADR-0150 point 3).
public protocol RemoteHelperService: Sendable {
    // At the helper's start: the settings and the sessions it may take back.
    func helperHello(_ hello: RemoteHelperHello) async throws -> RemoteHelperState
    // The state once its sequence is past `after`, waiting up to `wait`.
    func helperState(after sequence: UInt64?, waiting wait: Duration) async throws -> RemoteHelperState
    // Goes through the update's bootstrap, which an osmatesd of any build reads (ADR-0093 point 15).
    func handOff(_ sessions: [RemoteDetachedSession]) async throws
    // An older client's DELETE, a session idle 30 minutes, or a paired Mac's `osmates mcp --mac` that ended.
    func endRemoteSession(_ id: RemoteSessionID) async throws
    // Refuses a token as opening a session would, for a request whose session is gone.
    func checkRemoteToken(_ token: RemoteTokenDigest) async throws
}

// osmates-remoted's side of This Network: what it reports, the pairings it carries and the dials it answers.
public protocol RemoteDeviceHelperService: Sendable {
    func reportNetwork(_ state: RemoteNetworkState) async throws
    // Waits for the person to type the code here, or for the window's end.
    func askPairing(_ ask: PairingAsk) async throws -> PairingAnswer
    // The Mac that asked went before its code was typed.
    func pairingAskEnded(_ fingerprint: DeviceFingerprint) async throws
    // The other Mac's person did not confirm: its key goes from the Macs that may connect here.
    func forgetPairedMac(_ fingerprint: DeviceFingerprint) async throws
    // The person confirmed here that the host said it paired with this Mac.
    func rememberRemoteMac(_ mac: RemoteMac) async throws -> RemoteMac
    // The socket goes to the app or the command line that asked; a failure ends their wait with why. Throws once
    // osmatesd stopped waiting for the dial.
    func dialed(_ dial: RemoteDialID, _ outcome: RemoteDialOutcome, socket: FileHandle?) async throws
    // Each connection of a paired Mac, at its start and its end, for the trail.
    func deviceConnection(_ device: RemoteDeviceID, route: DeviceProtocol.Route, address: String, opened: Bool)
        async throws -> DeviceReference
    // What came of the person's ask of the device key that the state carried.
    func deviceKeyDone(_ request: DeviceKeyRequest, _ outcome: DeviceKeyOutcome) async throws
}

// The browser at this Mac's tailnet name, for the person: a link that adds a passkey (ADR-0174). A passkey is listed
// with the paired Macs and removed as one is.
public protocol RemotePasskeyService: Sendable {
    // Refused unless the Tailnet listener serves.
    func invitePasskey() async throws -> PasskeyInvite
}

// osmates-remoted's side of the Tailnet listener: what it serves, and the passkeys and subscriptions it checked.
public protocol RemotePasskeyHelperService: Sendable {
    func reportTailnet(_ state: TailnetState) async throws
    // The link's code works once, within 10 minutes, at the name the listener serves.
    func registerPasskey(_ registration: PasskeyRegistration) async throws -> DeviceReference
    // Refused when the counter didn't rise, so that a copied passkey's later use fails.
    func passkeySignedIn(_ passkey: RemoteDeviceID, signCount: UInt32) async throws -> DeviceReference
    func addPushSubscription(_ subscription: PushSubscription, for passkey: RemoteDeviceID) async throws
    // The push service said the subscription is gone, or the browser turned notifications off.
    func removePushSubscription(_ endpoint: String, for passkey: RemoteDeviceID) async throws
}

// Cloud Clients for the person: the clients allowed, the Mac's answer each new one waits for, and revocation
// (ADR-0194). Only the app answers: the approval is the person's on this Mac.
public protocol CloudClientService: Sendable {
    func cloudGrants() async throws -> [CloudGrant]
    // By id; its sessions end at once, with their leases, and its tokens stop working.
    func revokeCloudGrant(_ id: CloudGrantID) async throws
    // The pending answers once their sequence is past `after`, waiting up to `wait`.
    func cloudConsents(after sequence: UInt64?, waiting wait: Duration) async throws -> CloudConsents
    func answerCloudConsent(_ id: CloudConsentID, allow: Bool) async throws
}

// osmates-remoted's side of Cloud Clients: what it serves, the funnel it added, and the authorization server's
// requests, which osmatesd decides as it decides tokens (ADR-0194).
public protocol CloudClientHelperService: Sendable {
    func reportCloud(_ state: CloudState) async throws
    // Before the helper adds the funnel, so that a crash in between still has it removed; nil once removed.
    func recordFunnel(_ record: FunnelRecord?) async throws
    func registerCloudClient(_ registration: CloudRegistration) async throws -> CloudRegistered
    // A registered client by its id, for the authorization page; nil when there is none.
    func cloudClient(_ id: String) async throws -> CloudClientRecord?
    // Waits for the person's answer on the Mac; the code comes back once, and only after an Allow.
    func requestCloudConsent(_ request: CloudConsentRequest) async throws -> String
    func cloudToken(_ request: CloudTokenRequest) async throws -> CloudTokenOutcome
    // What an access token stands for, while it is live and for this server; remoteTokenRefused otherwise.
    func checkCloudToken(_ token: RemoteTokenDigest) async throws -> CloudAccess
}

// A machine's view for a device: a socket of view messages from the worker (ADR-0174 point 1).
public protocol RemoteViewOpener: Sendable {
    func openView(of machine: String, as device: RemoteDeviceID) async throws -> FileHandle
}

// A paired Mac's requests through the helper (ADR-0151 point 7).
public protocol RemoteDeviceRequests: Sendable {
    func machines(as device: RemoteDeviceID) async throws -> [RemoteMachine]
    func questions(as device: RemoteDeviceID, after sequence: UInt64?, waiting wait: Duration) async throws
        -> [ApprovalRequest]
    func answer(_ question: ApprovalID, with answer: ApprovalAnswer, as device: RemoteDeviceID) async throws
    // Typed from the password this Mac keeps, recorded by the device (ADR-0034, ADR-0174).
    func signIn(_ machine: String, assumingLocked: Bool, as device: RemoteDeviceID) async throws -> Verification
    // Recorded by the device (ADR-0085, ADR-0174).
    func control(_ change: PersonControl, of machine: String, as device: RemoteDeviceID) async throws
    // Nil without a session's snapshot (ADR-0079).
    func sessionUndo(of machine: String, as device: RemoteDeviceID) async throws -> RemoteSessionUndo?
    // Only while `snapshot` is still the machine's latest session snapshot (ADR-0077 point 10).
    func undoAgentSession(of machine: String, expecting snapshot: UUID, as device: RemoteDeviceID) async throws
    // Start opens no window on this Mac (ADR-0151 point 1).
    func power(_ action: RemoteMachinePower, of machine: String, as device: RemoteDeviceID) async throws
}

// For the app's marks alone (ADR-0174).
public protocol RemoteViewersService: Sendable {
    func remoteViewers(after sequence: UInt64?, waiting wait: Duration) async throws -> RemoteViewers
}

// Where osmatesd keeps Remote's settings, the digests of the person's tokens and the paired Macs.
public protocol RemoteStore: Sendable {
    // Off when nothing was stored yet.
    func loadSettings() throws -> RemoteSettings
    func saveSettings(_ settings: RemoteSettings) throws
    // Empty when nothing was stored yet.
    func loadTokens() throws -> RemoteTokenBook
    func saveTokens(_ book: RemoteTokenBook) throws
    func loadDevices() throws -> RemoteDeviceBook
    func saveDevices(_ book: RemoteDeviceBook) throws
    // Empty when nothing was stored yet (ADR-0194).
    func loadCloudClients() throws -> CloudClientBook
    func saveCloudClients(_ book: CloudClientBook) throws
}

// osmates-remoted exits when nothing is on, and launchd starts it again for a message on its own Mach service.
public protocol RemoteHelperLauncher: Sendable {
    func wake() async
}

// The lines of a socket osmates-remoted handed over through osmatesd: what it parsed and wrote again (ADR-0151 point 5).
public protocol LineChannel: AnyObject, Sendable {
    // Ends when the helper closes its end.
    var lines: AsyncStream<Data> { get }
    // False once the helper's end went.
    @discardableResult
    func send(_ line: Data) async -> Bool
    // The helper reads what was sent, then the end of it.
    func finishWriting()
    func close()
}

// A paired Mac's events or a pairing, through this Mac's helper.
public typealias RemoteMacLines = @Sendable (RemoteMacRequest) async throws -> any LineChannel

// What a browse of Bonjour's `_osmates._tcp` says.
public enum NearbyMacsUpdate: Hashable, Sendable {
    // The instances' names, sorted.
    case found([String])
    // macOS keeps OSMates off the local network, so Bonjour finds nothing and announces nothing (TN3179).
    case localNetworkDenied
}

// Bonjour's `_osmates._tcp` instances; browsing ends with the stream's consumer (ADR-0151 point 10).
public protocol NearbyMacs: Sendable {
    func browse() -> AsyncStream<NearbyMacsUpdate>
}
