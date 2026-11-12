import CryptoKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// osmatesd as the Tailnet listener reaches it, in memory.
public final class FakePasskeyHelper: RemotePasskeyHelperService, RemoteDeviceRequests, Sendable {
    private struct State {
        var reports: [TailnetState] = []
        var registrations: [PasskeyRegistration] = []
        var signIns: [(RemoteDeviceID, UInt32)] = []
        var subscriptions: [(RemoteDeviceID, PushSubscription)] = []
        var removed: [(RemoteDeviceID, String)] = []
        var machines: [RemoteMachine] = []
        var questions: [ApprovalRequest] = []
        var answers: [(ApprovalID, ApprovalAnswer, RemoteDeviceID)] = []
        var reads: [RemoteDeviceID] = []
        var refusal: ServiceError?
        var registered: DeviceReference?
        var machineSignIns: [(String, Bool, RemoteDeviceID)] = []
        var controls: [(PersonControl, String, RemoteDeviceID)] = []
        var undoReads: [(String, RemoteDeviceID)] = []
        var undoTargets: [String: RemoteSessionUndo] = [:]
        var undos: [(String, UUID, RemoteDeviceID)] = []
        var powers: [(RemoteMachinePower, String, RemoteDeviceID)] = []
        var machineRefusal: ServiceError?
        // Requests of machines that wait for `release()`, nil while each answers at once.
        var held: [CheckedContinuation<Void, Never>]?
    }

    private let state = Mutex(State())

    public init(machines: [RemoteMachine] = [], questions: [ApprovalRequest] = []) {
        state.withLock {
            $0.machines = machines
            $0.questions = questions
        }
    }

    public var reports: [TailnetState] { state.withLock { $0.reports } }
    public var registrations: [PasskeyRegistration] { state.withLock { $0.registrations } }
    public var signIns: [(RemoteDeviceID, UInt32)] { state.withLock { $0.signIns } }
    public var subscriptions: [(RemoteDeviceID, PushSubscription)] { state.withLock { $0.subscriptions } }
    public var removed: [(RemoteDeviceID, String)] { state.withLock { $0.removed } }
    public var answers: [(ApprovalID, ApprovalAnswer, RemoteDeviceID)] { state.withLock { $0.answers } }
    // The device each read of the machines or the questions came as.
    public var reads: [RemoteDeviceID] { state.withLock { $0.reads } }
    // The Bool is whether the Sign In assumed a lock.
    public var machineSignIns: [(String, Bool, RemoteDeviceID)] { state.withLock { $0.machineSignIns } }
    public var controls: [(PersonControl, String, RemoteDeviceID)] { state.withLock { $0.controls } }
    public var undoReads: [(String, RemoteDeviceID)] { state.withLock { $0.undoReads } }
    public var undos: [(String, UUID, RemoteDeviceID)] { state.withLock { $0.undos } }
    public var powers: [(RemoteMachinePower, String, RemoteDeviceID)] { state.withLock { $0.powers } }
    public var machineRequests: Int {
        state.withLock { state in
            state.machineSignIns.count + state.controls.count + state.undoReads.count + state.undos.count
                + state.powers.count
        }
    }

    // An undo that expects another snapshot is refused as osmatesd refuses it.
    public func setSessionUndo(_ undo: RemoteSessionUndo?, of machine: String) {
        state.withLock { $0.undoTargets[machine] = undo }
    }

    // What the next requests of a machine are refused with, as osmatesd would.
    public func refuseMachines(_ error: ServiceError?) {
        state.withLock { $0.machineRefusal = error }
    }

    // From now on a request of a machine answers only at `release()`, as a shutdown that takes its time.
    public func hold() {
        state.withLock { $0.held = $0.held ?? [] }
    }

    public func release() {
        let waiting = state.withLock { state in
            defer { state.held = nil }
            return state.held ?? []
        }
        for continuation in waiting {
            continuation.resume()
        }
    }

    private func machineRequest(_ record: @escaping @Sendable (inout State) -> Void) async throws {
        await withCheckedContinuation { continuation in
            let waits = state.withLock { state -> Bool in
                record(&state)
                guard state.held != nil else { return false }
                state.held?.append(continuation)
                return true
            }
            if !waits { continuation.resume() }
        }
        if let refusal = state.withLock({ $0.machineRefusal }) { throw refusal }
    }

    // What the next registration or sign-in is refused with, as osmatesd would.
    public func refuse(_ error: ServiceError?) {
        state.withLock { $0.refusal = error }
    }

    public func ask(_ questions: [ApprovalRequest]) {
        state.withLock { $0.questions = questions }
    }

    public func reportTailnet(_ report: TailnetState) async throws {
        state.withLock { $0.reports.append(report) }
    }

    public func registerPasskey(_ registration: PasskeyRegistration) async throws -> DeviceReference {
        try state.withLock { state in
            if let refusal = state.refusal { throw refusal }
            state.registrations.append(registration)
            let reference = DeviceReference(
                id: .passkey(), name: registration.name, fingerprint: DeviceFingerprint(spki: registration.publicKey))
            state.registered = reference
            return reference
        }
    }

    public func passkeySignedIn(_ passkey: RemoteDeviceID, signCount: UInt32) async throws -> DeviceReference {
        try state.withLock { state in
            if let refusal = state.refusal { throw refusal }
            state.signIns.append((passkey, signCount))
            return DeviceReference(id: passkey, name: "Passkey", fingerprint: DeviceFingerprint(spki: Data()))
        }
    }

    public func addPushSubscription(_ subscription: PushSubscription, for passkey: RemoteDeviceID) async throws {
        state.withLock { $0.subscriptions.append((passkey, subscription)) }
    }

    public func removePushSubscription(_ endpoint: String, for passkey: RemoteDeviceID) async throws {
        state.withLock { $0.removed.append((passkey, endpoint)) }
    }

    public func machines(as device: RemoteDeviceID) async throws -> [RemoteMachine] {
        state.withLock { state in
            state.reads.append(device)
            return state.machines
        }
    }

    // Every question past `sequence`, at once: a wait for a later one returns what there is when `wait` ends.
    public func questions(as device: RemoteDeviceID, after sequence: UInt64?, waiting wait: Duration) async throws
        -> [ApprovalRequest]
    {
        state.withLock { $0.reads.append(device) }
        let deadline = ContinuousClock.now + wait
        repeat {
            let found = state.withLock { state in state.questions.filter { $0.sequence > (sequence ?? 0) } }
            if !found.isEmpty || sequence == nil { return found }
            try await Task.sleep(for: .milliseconds(5))
        } while ContinuousClock.now < deadline
        return []
    }

    public func answer(_ question: ApprovalID, with answer: ApprovalAnswer, as device: RemoteDeviceID) async throws {
        state.withLock { $0.answers.append((question, answer, device)) }
    }

    public func signIn(_ machine: String, assumingLocked: Bool, as device: RemoteDeviceID) async throws
        -> Verification
    {
        try await machineRequest { $0.machineSignIns.append((machine, assumingLocked, device)) }
        return Verification(.verified, "the login screen went away")
    }

    public func control(_ change: PersonControl, of machine: String, as device: RemoteDeviceID) async throws {
        try await machineRequest { $0.controls.append((change, machine, device)) }
    }

    public func sessionUndo(of machine: String, as device: RemoteDeviceID) async throws -> RemoteSessionUndo? {
        try await machineRequest { $0.undoReads.append((machine, device)) }
        return state.withLock { $0.undoTargets[machine] }
    }

    public func undoAgentSession(of machine: String, expecting snapshot: UUID, as device: RemoteDeviceID)
        async throws
    {
        try await machineRequest { $0.undos.append((machine, snapshot, device)) }
        guard let latest = state.withLock({ $0.undoTargets[machine] }) else {
            throw ServiceError.invalidInput("\(machine) has no snapshot of an agent's session to go back to.")
        }
        guard latest.snapshot == snapshot else {
            throw ServiceError.sessionSnapshotChanged(machine: machine, latest: "newer")
        }
    }

    public func power(_ action: RemoteMachinePower, of machine: String, as device: RemoteDeviceID) async throws {
        try await machineRequest { $0.powers.append((action, machine, device)) }
    }
}

// Tailscale's command line as the tests set it: this Mac's name and addresses, and the PEM `tailscale cert` gives.
public final class FakeTailnetSource: TailnetSource, Sendable {
    private let state:
        Mutex<(found: Result<TailnetSelf, TailnetProblem>, pem: Result<String, TailnetProblem>, asks: Int)>

    public init(found: Result<TailnetSelf, TailnetProblem>, pem: Result<String, TailnetProblem>) {
        state = Mutex((found, pem, 0))
    }

    public var asks: Int { state.withLock { $0.asks } }

    public func set(found: Result<TailnetSelf, TailnetProblem>? = nil, pem: Result<String, TailnetProblem>? = nil) {
        state.withLock { state in
            if let found { state.found = found }
            if let pem { state.pem = pem }
        }
    }

    public func status() async throws(TailnetProblem) -> TailnetSelf {
        try state.withLock { state in
            state.asks += 1
            return state.found
        }.get()
    }

    public func certificate(for name: TailnetName) async throws(TailnetProblem) -> String {
        try state.withLock { $0.pem }.get()
    }
}

// A VAPID key in memory, which no keychain holds.
public final class FakePushSigner: PushSigner, Sendable {
    public let key = P256.Signing.PrivateKey()

    public init() {}

    public func publicKey() throws -> Data {
        key.publicKey.x963Representation
    }

    public func sign(_ data: Data) throws -> Data {
        try key.signature(for: data).rawRepresentation
    }
}

// Push services that answer each POST with `status` and keep what came.
public final class FakePushTransport: PushTransport, Sendable {
    public struct Post: Sendable {
        public var body: Data
        public var url: URL
        public var headers: [HTTPField]

        public func header(_ name: String) -> String? {
            headers.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
        }
    }

    private let state = Mutex<(posts: [Post], status: Int)>(([], 201))

    public init(status: Int = 201) {
        state.withLock { $0.status = status }
    }

    public var posts: [Post] { state.withLock { $0.posts } }

    public func post(_ body: Data, to url: URL, headers: [HTTPField]) async throws -> Int {
        state.withLock { state in
            state.posts.append(Post(body: body, url: url, headers: headers))
            return state.status
        }
    }
}

// The person's link for a passkey, for the app's models.
public actor FakeRemotePasskeyService: RemotePasskeyService {
    public private(set) var invites = 0
    public var refusal: ServiceError?
    private let site: TailnetName?

    public init(site: TailnetName? = TailnetName("studio.tail1234.ts.net")) {
        self.site = site
    }

    public func refuse(_ error: ServiceError?) {
        refusal = error
    }

    public func invitePasskey() async throws -> PasskeyInvite {
        if let refusal { throw refusal }
        guard let site else { throw ServiceError.remoteUnavailable("it isn't serving yet") }
        invites += 1
        return PasskeyInvite(
            link: PasskeyInvite.link(site, code: "AAAAAAAAAAAAAAAAAAAAAA"), site: site,
            expiresAt: Date(timeIntervalSince1970: 1_800_000_000))
    }
}
