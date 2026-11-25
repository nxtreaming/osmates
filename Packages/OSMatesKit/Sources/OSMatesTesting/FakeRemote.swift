import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// Remote's settings and tokens in memory, with what was saved, as osmatesd's files would hold them (ADR-0150).
public final class FakeRemoteStore: RemoteStore, Sendable {
    private let state = Mutex(
        (settings: RemoteSettings?.none, book: RemoteTokenBook?.none, devices: RemoteDeviceBook?.none, saves: 0))
    private let failing = Mutex(false)
    private let cloudBook = Mutex<CloudClientBook?>(nil)

    public init(
        settings: RemoteSettings? = nil, book: RemoteTokenBook? = nil, devices: RemoteDeviceBook? = nil,
        cloud: CloudClientBook? = nil
    ) {
        state.withLock {
            $0.settings = settings
            $0.book = book
            $0.devices = devices
        }
        cloudBook.withLock { $0 = cloud }
    }

    public var settings: RemoteSettings? { state.withLock { $0.settings } }
    public var book: RemoteTokenBook? { state.withLock { $0.book } }
    public var devices: RemoteDeviceBook? { state.withLock { $0.devices } }
    public var saves: Int { state.withLock { $0.saves } }

    // The bytes tokens.json would hold.
    public var storedTokens: String {
        let data = (try? JSONEncoder().encode(book ?? RemoteTokenBook())) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    // As the person's files held them before osmatesd read them.
    public func saveSettingsQuietly(_ settings: RemoteSettings) {
        state.withLock { $0.settings = settings }
    }

    public func failSaves(_ fails: Bool = true) {
        failing.withLock { $0 = fails }
    }

    public func loadSettings() throws -> RemoteSettings {
        state.withLock { $0.settings } ?? RemoteSettings()
    }

    public func saveSettings(_ settings: RemoteSettings) throws {
        if failing.withLock({ $0 }) { throw CocoaError(.fileWriteNoPermission) }
        state.withLock {
            $0.settings = settings
            $0.saves += 1
        }
    }

    public func loadTokens() throws -> RemoteTokenBook {
        state.withLock { $0.book } ?? RemoteTokenBook()
    }

    public func saveTokens(_ book: RemoteTokenBook) throws {
        if failing.withLock({ $0 }) { throw CocoaError(.fileWriteNoPermission) }
        state.withLock {
            $0.book = book
            $0.saves += 1
        }
    }

    public func loadDevices() throws -> RemoteDeviceBook {
        state.withLock { $0.devices } ?? RemoteDeviceBook()
    }

    public func saveDevices(_ book: RemoteDeviceBook) throws {
        if failing.withLock({ $0 }) { throw CocoaError(.fileWriteNoPermission) }
        state.withLock {
            $0.devices = book
            $0.saves += 1
        }
    }

    public var cloud: CloudClientBook? { cloudBook.withLock { $0 } }

    // The bytes cloud.json would hold.
    public var storedCloudClients: String {
        let data = (try? JSONEncoder().encode(cloud ?? CloudClientBook())) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    public func loadCloudClients() throws -> CloudClientBook {
        cloudBook.withLock { $0 } ?? CloudClientBook()
    }

    public func saveCloudClients(_ book: CloudClientBook) throws {
        if failing.withLock({ $0 }) { throw CocoaError(.fileWriteNoPermission) }
        cloudBook.withLock { $0 = book }
        state.withLock { $0.saves += 1 }
    }
}

// Counts osmatesd's wakes of osmates-remoted.
public final class FakeRemoteHelperLauncher: RemoteHelperLauncher, Sendable {
    private let count = Mutex(0)

    public init() {}

    public var wakes: Int { count.withLock { $0 } }

    public func wake() async {
        count.withLock { $0 += 1 }
    }
}

// osmatesd as osmates-remoted's own session sees it, with the sessions it was handed and those it ended.
public final class FakeRemoteHelperService: RemoteHelperService, Sendable {
    private struct State {
        var state: RemoteHelperState
        var handed: [[RemoteDetachedSession]] = []
        var ended: [RemoteSessionID] = []
        var failure: (any Error & Sendable)?
        var silent = false
        var holdingHandOffs = false
        var handOffs: [UUID: CheckedContinuation<Bool, Never>] = [:]
    }

    private let current: Mutex<State>

    public init(settings: RemoteSettings = RemoteSettings(local: true)) {
        current = Mutex(State(state: RemoteHelperState(sequence: 1, settings: settings)))
    }

    public var handed: [[RemoteDetachedSession]] { current.withLock { $0.handed } }
    public var ended: [RemoteSessionID] { current.withLock { $0.ended } }

    // What the helper's next wait returns.
    public func change(_ body: (inout RemoteHelperState) -> Void) {
        current.withLock { state in
            body(&state.state)
            state.state.sequence += 1
        }
    }

    // Every request fails so from now on, as with osmatesd gone or of another build.
    public func fail(with error: (any Error & Sendable)?) {
        current.withLock { $0.failure = error }
    }

    // The helper's waits get no answer from now on, as from an osmatesd that hangs; only their cancel ends them.
    public func goSilent() {
        current.withLock { $0.silent = true }
    }

    // Hand-offs wait from now until `releaseHandOffs` or their cancellation, and those waiting are counted.
    public func holdHandOffs() {
        current.withLock { $0.holdingHandOffs = true }
    }

    public func releaseHandOffs() {
        let waiting = current.withLock { state in
            defer {
                state.holdingHandOffs = false
                state.handOffs = [:]
            }
            return state.handOffs.values
        }
        for continuation in waiting {
            continuation.resume(returning: true)
        }
    }

    public var handOffsWaiting: Int { current.withLock { $0.handOffs.count } }

    public func helperHello(_ hello: RemoteHelperHello = RemoteHelperHello(fingerprint: nil)) async throws
        -> RemoteHelperState
    {
        try current.withLock { state in
            if let failure = state.failure { throw failure }
            return state.state
        }
    }

    public func helperState(after sequence: UInt64?, waiting wait: Duration) async throws -> RemoteHelperState {
        while current.withLock({ $0.silent }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        let deadline = ContinuousClock.now + wait
        while current.withLock({ $0.failure == nil && $0.state.sequence == sequence }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        return try await helperHello()
    }

    public func handOff(_ sessions: [RemoteDetachedSession]) async throws {
        let id = UUID()
        let released = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let now: Bool? = current.withLock { state in
                    guard state.holdingHandOffs else { return true }
                    guard !Task.isCancelled else { return false }
                    state.handOffs[id] = continuation
                    return nil
                }
                if let now {
                    continuation.resume(returning: now)
                }
            }
        } onCancel: {
            current.withLock { $0.handOffs.removeValue(forKey: id) }?.resume(returning: false)
        }
        guard released else { throw CancellationError() }
        current.withLock { $0.handed.append(sessions) }
    }

    public func endRemoteSession(_ id: RemoteSessionID) async throws {
        current.withLock {
            $0.ended.append(id)
            $0.state.open.remove(id)
        }
    }

    public func checkRemoteToken(_ token: RemoteTokenDigest) async throws {
        _ = try await helperHello()
    }
}

// Remote as the app and the command line reach it, in memory: tokens, Local's switch and the sessions of clients.
public actor FakeRemoteService: RemoteService {
    public private(set) var status = RemoteStatus(
        settings: RemoteSettings(), tokens: 0, connections: 0, helperRunning: false)
    public private(set) var tokens: [RemoteToken] = []
    public var connections: [RemoteConnection] = []
    public var failure: ServiceError?
    // A revoke's alone, as an osmatesd that couldn't save the tokens.
    public private(set) var revokeFailure: ServiceError?
    // Tokens made that answer only at `releaseCreates()`, nil while each answers at once.
    private var heldCreates: [CheckedContinuation<Void, Never>]?

    public init() {}

    public func holdCreates() {
        heldCreates = heldCreates ?? []
    }

    public var waitingCreates: Int {
        heldCreates?.count ?? 0
    }

    public func releaseCreates() {
        let waiting = heldCreates ?? []
        heldCreates = nil
        for continuation in waiting {
            continuation.resume()
        }
    }

    public func failing(_ error: ServiceError?) {
        failure = error
    }

    public func failingRevokes(_ error: ServiceError?) {
        revokeFailure = error
    }

    public func connect(_ connection: RemoteConnection) {
        connections.append(connection)
        status.connections = connections.count
    }

    // osmates-remoted connected to osmatesd, some time after Local or This Network turned on.
    public func helperStarted() {
        status.helperRunning = status.settings.servesAnything
        status.networkListening = status.settings.network
    }

    // The Tailnet listener's state, as osmates-remoted reports it.
    public func report(tailnet: TailnetState) {
        status.tailnet = tailnet
    }

    // This Mac's key and This Network's problem, as osmates-remoted reports them.
    public func report(fingerprint: DeviceFingerprint?, problem: String? = nil, key: DeviceKeyProblem? = nil) {
        status.fingerprint = fingerprint
        status.networkProblem = problem ?? key?.reason
        status.deviceKey = key
    }

    public func remoteStatus() async throws -> RemoteStatus {
        if let failure { throw failure }
        return status
    }

    public func changeRemoteSettings(_ change: RemoteSettingsChange) async throws -> RemoteStatus {
        if let failure { throw failure }
        let settings = change.applied(to: status.settings)
        status.settings = settings
        if !settings.servesAnything {
            status.helperRunning = false
        }
        if !settings.network {
            status.networkListening = false
        }
        if !settings.tailnet {
            status.tailnet = .off
        }
        if !settings.local {
            connections = []
        }
        status.connections = connections.count
        return status
    }

    public func remoteTokens() async throws -> [RemoteToken] {
        if let failure { throw failure }
        return tokens
    }

    public func createRemoteToken(_ request: RemoteTokenRequest) async throws -> RemoteTokenCreated {
        if heldCreates != nil {
            await withCheckedContinuation { heldCreates?.append($0) }
        }
        if let failure { throw failure }
        do {
            try request.check(against: tokens)
        } catch {
            throw ServiceError.invalidInput(error.description)
        }
        let token = RemoteToken(name: request.name, profile: request.profile, createdAt: .now)
        tokens.append(token)
        status.tokens = tokens.count
        return RemoteTokenCreated(token: token, secret: RemoteTokenSecret.make().text)
    }

    public func revokeRemoteToken(_ name: String) async throws {
        if let failure = failure ?? revokeFailure { throw failure }
        guard let index = tokens.firstIndex(where: { $0.id.rawValue == name || $0.name == name }) else {
            throw ServiceError.invalidInput(RemoteTokenProblem.noSuchToken(name).description)
        }
        let id = tokens.remove(at: index).id
        connections.removeAll { $0.token == id }
        status.tokens = tokens.count
        status.connections = connections.count
    }

    public func remoteConnections() async throws -> [RemoteConnection] {
        if let failure { throw failure }
        return connections
    }
}

// Two known tokens, a session per hello that only its token takes back, and the machines a test makes.
public final class FakeRemoteSessionOpener: RemoteSessionOpener, Sendable {
    public struct Opened: Sendable {
        public var hello: RemoteAgentHello
        public var session: RemoteAgentSession
    }

    public let secret = RemoteTokenSecret.make()
    // Another token of the person's, for another client.
    public let otherSecret = RemoteTokenSecret.make()
    // A cloud client's access token of `grant`, and the one its refresh gave next (ADR-0194).
    public let cloudSecret = CloudSecret.make(CloudSecret.access)
    public let nextCloudSecret = CloudSecret.make(CloudSecret.access)
    public let grant = CloudGrantID()
    public let supervisor: VirtualMachineSupervisor
    public let jobs: JobQueue
    private let tokens = [RemoteTokenID(), RemoteTokenID()]
    private let profile: AgentProfile
    private let expiresAt: Date?
    private let now: @Sendable () -> Date
    private let state = Mutex(
        (
            opened: [Opened](), ended: [RemoteSessionID](), closed: [RemoteSessionID](),
            revoked: Set<RemoteTokenDigest>(), unpaired: Set<RemoteDeviceID>(), cloudChecks: 0
        ))
    private let gate = Mutex((holding: false, waiting: [CheckedContinuation<Void, Never>]()))

    // Its tokens have `profile` and last until `expiresAt`, by the clock of `now`.
    public init(
        profile: AgentProfile = .operator, expiresAt: Date? = nil, now: @escaping @Sendable () -> Date = { .now }
    ) {
        self.profile = profile
        self.expiresAt = expiresAt
        self.now = now
        supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(), library: .fake(store: FakeMachineStore()),
            hostNetwork: FakeHostNetwork(), processes: FakeProcessMonitor(running: [99]), processIdentifier: 1,
            version: "1")
        jobs = JobQueue(service: supervisor, output: FakeJobOutputStore(), host: FakeHostFileSystem())
    }

    public var opened: [Opened] { state.withLock { $0.opened } }
    public var ended: [RemoteSessionID] { state.withLock { $0.ended } }
    public var closed: [RemoteSessionID] { state.withLock { $0.closed } }

    // osmatesd refuses the token from now on, as after the person revoked it.
    public func revoke(_ secret: RemoteTokenSecret) {
        _ = state.withLock { $0.revoked.insert(secret.digest) }
    }

    public func machine(_ name: String = "dev") async throws {
        _ = try await supervisor.createMachine(
            MachineRequest(
                name: name, image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30,
                display: DisplaySpec(width: 1280, height: 800)))
    }

    // Every open waits from now until `release`, as osmatesd's answer can.
    public func hold() {
        gate.withLock { $0.holding = true }
    }

    public func release() {
        let waiting = gate.withLock { gate in
            defer { gate = (false, []) }
            return gate.waiting
        }
        for continuation in waiting {
            continuation.resume()
        }
    }

    // The opens waiting for `release`.
    public var waiting: Int { gate.withLock { $0.waiting.count } }

    public func open(_ hello: RemoteAgentHello) async throws -> any RemoteSessionLink {
        await withCheckedContinuation { continuation in
            let now = gate.withLock { gate in
                guard gate.holding else { return true }
                gate.waiting.append(continuation)
                return false
            }
            if now {
                continuation.resume()
            }
        }
        let credential: RemoteCredentialID
        let sessionProfile: AgentProfile
        switch hello.credential {
        case .token(let digest):
            credential = .token(tokens[try accepted(digest)])
            sessionProfile = profile
        case .device(let device, let client):
            guard !state.withLock({ $0.unpaired.contains(device) }) else {
                throw ServiceError.deviceNotAllowed("it isn't paired with this Mac")
            }
            credential = .device(device, client: client.client.key)
            sessionProfile = client.profile
        case .cloud(let digest):
            credential = .cloud(try checkedCloud(digest).grant)
            sessionProfile = profile
        }
        // As osmatesd answers: an older client's session is its own token's alone, a paired Mac's command's its own,
        // and one that ended is nobody's.
        if hello.era != .modern, let owner = hello.resuming.flatMap(owner(of:)), owner != credential {
            throw ServiceError.remoteUnavailable("the session ended")
        }
        if let resuming = hello.resuming, state.withLock({ $0.ended.contains(resuming) }) {
            throw ServiceError.remoteUnavailable("the session ended")
        }
        // Opened after any state the helper's tests send, which then end it only with a sequence of .max.
        let session = RemoteAgentSession(
            id: hello.resuming ?? RemoteSessionID(), credential: credential, profile: sessionProfile, era: hello.era,
            opened: .max, expiresAt: credential.token == nil ? nil : expiresAt)
        state.withLock { $0.opened.append(Opened(hello: hello, session: session)) }
        return Link(session: session, opener: self)
    }

    public func check(_ token: RemoteTokenDigest) async throws {
        _ = try accepted(token)
    }

    public func checkCloud(_ token: RemoteTokenDigest) async throws -> CloudAccess {
        state.withLock { $0.cloudChecks += 1 }
        return try checkedCloud(token)
    }

    // The access tokens osmatesd was asked about.
    public var cloudChecks: Int { state.withLock { $0.cloudChecks } }

    // Both access tokens are the grant's for an hour, by the clock of `now`, until revoked.
    private func checkedCloud(_ token: RemoteTokenDigest) throws -> CloudAccess {
        let known = [cloudSecret, nextCloudSecret].contains { token.matches($0.digest) }
        guard known, !state.withLock({ $0.revoked.contains(token) }) else { throw ServiceError.remoteTokenRefused }
        return CloudAccess(grant: grant, expiresAt: (expiresAt ?? now().addingTimeInterval(3600)))
    }

    private func owner(of session: RemoteSessionID) -> RemoteCredentialID? {
        state.withLock { $0.opened.first { $0.session.id == session }?.session.credential }
    }

    // osmatesd refuses the Mac from now on, as after the person unpaired it.
    public func unpair(_ device: RemoteDeviceID) {
        _ = state.withLock { $0.unpaired.insert(device) }
    }

    private func accepted(_ token: RemoteTokenDigest) throws -> Int {
        let known = [secret, otherSecret].firstIndex { token.matches($0.digest) }
        let revoked = state.withLock { $0.revoked.contains(token) }
        guard let known, !revoked, expiresAt.map({ now() < $0 }) ?? true else {
            throw ServiceError.remoteTokenRefused
        }
        return known
    }

    fileprivate func didEnd(_ id: RemoteSessionID) {
        state.withLock { $0.ended.append(id) }
    }

    fileprivate func didClose(_ id: RemoteSessionID) {
        state.withLock { $0.closed.append(id) }
    }

    private final class Link: RemoteSessionLink {
        let session: RemoteAgentSession
        let opener: FakeRemoteSessionOpener

        init(session: RemoteAgentSession, opener: FakeRemoteSessionOpener) {
            self.session = session
            self.opener = opener
        }

        var service: any VirtualMachineService { opener.supervisor }
        var jobs: any JobService { opener.jobs }
        var access: (any AgentAccessService)? { nil }
        var edition: (any EditionSource)? { opener.supervisor.editions }
        var policy: (any ManagedPolicySource)? { opener.supervisor.policy }

        func end() async {
            opener.didEnd(session.id)
        }

        func close() async {
            opener.didClose(session.id)
        }
    }
}

// A listener the helper's tests start and close.
public final class FakeRemoteListener: RemoteListener, Sendable {
    private let closes = Mutex(0)

    public init() {}

    public var closed: Int { closes.withLock { $0 } }

    public func close() async {
        closes.withLock { $0 += 1 }
    }
}

// An endpoint that answers every request it takes with 200 and its body, and hands over the sessions a test gives it.
public final class FakeRemoteEndpoint: RemoteEndpoint, Sendable {
    private let state = Mutex((sessions: [RemoteDetachedSession](), requests: 0, drains: 0))
    private let refusing: Bool

    // `refusing` answers 401 before any body, as a request without a token gets.
    public init(sessions: [RemoteDetachedSession] = [], refusing: Bool = false) {
        self.refusing = refusing
        state.withLock { $0.sessions = sessions }
    }

    public var requests: Int { state.withLock { $0.requests } }
    public var drains: Int { state.withLock { $0.drains } }

    public func screen(_ head: HTTPHead) -> HTTPAnswer? {
        refusing ? HTTPAnswer(status: 401) : nil
    }

    public func respond(to head: HTTPHead, body: Data, peer: String) async -> HTTPReply {
        state.withLock { $0.requests += 1 }
        return .answer(HTTPAnswer(status: 200, body: body))
    }

    public func keep(open: Set<RemoteSessionID>, detached: [RemoteDetachedSession], sequence: UInt64) async {}

    public func sweep() async {}

    public func drain() async -> [RemoteDetachedSession] {
        state.withLock { state in
            defer {
                state.sessions = []
                state.drains += 1
            }
            return state.sessions
        }
    }

    public func closeAll() async {
        state.withLock { $0.sessions = [] }
    }
}
