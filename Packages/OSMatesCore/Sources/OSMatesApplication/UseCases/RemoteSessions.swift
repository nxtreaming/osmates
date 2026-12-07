import Foundation
import OSMatesDomain

// A token or a paired Mac is the connection the person allowed; a session outlives its helper, and a paired Mac's its cut
// connection, by 2 minutes (ADR-0150, ADR-0151).
public actor RemoteSessions: RemoteService, RemoteHelperService {
    public struct Timing: Sendable {
        // How long a session waits for a helper to take it back.
        public var detached: Duration
        // How often a helper's wait for a change looks again.
        public var poll: Duration
        // A helper that went while something is on is started again after this, at most once in `wakeEvery`.
        public var wakePause: Duration
        public var wakeEvery: Duration
        // The Mac's clock can change, so a wait for expiry looks again at least this often.
        public var expiryCheck: Duration
        // How long the app or the command line waits for the helper to dial a paired Mac.
        public var dial: Duration
        // How long a new machine network waits for the listening helper to close it out.
        public var closeOut: Duration
        // How long the person's ask of the device key waits for the helper, a keychain dialog included.
        public var keyRequest: Duration
        // How long a cloud client's request waits for the person's answer on the Mac (ADR-0194).
        public var consent: Duration

        public init(
            detached: Duration = .seconds(120), poll: Duration = .milliseconds(100), wakePause: Duration = .seconds(2),
            wakeEvery: Duration = .seconds(10), expiryCheck: Duration = .seconds(60), dial: Duration = .seconds(30),
            closeOut: Duration = .seconds(10), keyRequest: Duration = .seconds(5 * 60),
            consent: Duration = CloudListener.consentWait
        ) {
            self.detached = detached
            self.poll = poll
            self.wakePause = wakePause
            self.wakeEvery = wakeEvery
            self.expiryCheck = expiryCheck
            self.dial = dial
            self.closeOut = closeOut
            self.keyRequest = keyRequest
            self.consent = consent
        }
    }

    // One XPC session of the helper holds a remote session at a time; a later one takes it.
    public struct Attachment: Hashable, Sendable {
        public let session: RemoteSessionID
        let number: UInt64
    }

    // An id has one lifecycle at a time, from the hello, hand-over or restart that starts it until its end is done.
    private struct Entry {
        let lifecycle: UInt64
        let credential: RemoteCredentialID
        let expiresAt: Date?
        var phase: Phase
        var countdown: Countdown?

        var session: Session? {
            if case .open(let session) = phase { session } else { nil }
        }

        var isRecovered: Bool {
            if case .recovered = phase { true } else { false }
        }

        // What the helper keeps.
        var isLive: Bool {
            switch phase {
            case .recovered, .open: true
            case .opening(let opening): !opening.ended
            case .ending: false
            }
        }
    }

    private enum Phase {
        // Found by a restarted osmatesd: no agent session until a hand-over or hello gives its era and address.
        case recovered
        // AgentAccess opens its agent session; an end or a hand-over meanwhile is carried out once that returns.
        case opening(Opening)
        case open(Session)
        // The id stays taken until its agent session and leases have ended.
        case ending
    }

    private struct Opening {
        let era: RemoteEra
        var ended = false
        // A draining helper's hello and hand-over come on two XPC sessions, so the hand-over can come first.
        var handed: RemoteDetachedSession?
        // 2026-07-28 hellos of its token, which take the session once it opens.
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    private struct Session {
        var agent: AgentSession
        var info: RemoteAgentSession
        // A paired Mac's: the client that Mac found, which a hand-over carries to the next osmatesd.
        var client: AgentClient?
        var attachment: UInt64?
        var mcpSession: String?
        var handoff: Data?
    }

    // The wait for a helper; only the latest one of the entry ends it.
    private struct Countdown {
        let number: UInt64
        let task: Task<Void, Never>
    }

    let store: any RemoteStore
    let access: AgentAccess
    let launcher: any RemoteHelperLauncher
    let timing: Timing
    // Counts a session's wait for a helper.
    private let clock: any Clock<Duration>
    let now: @Sendable () -> Date
    // The supervisor ends the session's leases and marks its snapshots, as for a process that exited.
    private let ended: @Sendable (AgentSessionID) async -> Void
    // osmatesd's own networks, which the Device listener closes out with vmnet's (ADR-0151 point 2).
    let machineNetworks: @Sendable () -> [IPRange]
    // The person's switches as stored; what Remote serves is them within the organization's keys (ADR-0195).
    private var settings: RemoteSettings?
    private var managed: ManagedPolicy
    private var book: RemoteTokenBook?
    private var sessions: [RemoteSessionID: Entry] = [:]
    private var sequence: UInt64 = 1
    // The latest state a helper applied: it asks for the next one only after it followed the last.
    private var applied: UInt64 = 0
    // This Network's: the paired Macs, the pairing window, what the helper reported and the dials it makes.
    var devices: RemoteDeviceBook?
    var pairing: PairingWindow?
    var pairingSequence: UInt64 = 0
    var pairingAsker: (fingerprint: DeviceFingerprint, reply: CheckedContinuation<PairingAnswer, Never>)?
    var pairingEnding: Task<Void, Never>?
    var lastPaired: PairedMac?
    var network: RemoteNetworkState = .off
    // As a dial or the person's ask found the key, This Network on or off.
    var outgoingKey: DeviceKeyProblem?
    var dials: [RemoteDialID: PendingDial] = [:]
    // The person's latest ask of the device key, and who waits for what came of it.
    var keyRequest: DeviceKeyRequest?
    var keyRequests: UInt64 = 0
    var keyWaiters: [UInt64: [CheckedContinuation<KeyDone?, Never>]] = [:]
    // Each paired Mac's open connections and the Mac as they began, so that the end of one an unpairing closed is
    // recorded as the Mac it was.
    var connected: [RemoteDeviceID: (reference: DeviceReference, count: Int)] = [:]
    // The Tailnet listener's, as the helper reported it, and the links that add a passkey by their code's digest.
    var tailnet: TailnetState = .off
    var invites: [RemoteTokenDigest: PasskeyInvite] = [:]
    // Cloud Clients': the registrations and grants, what the helper reported, the codes not yet redeemed, those
    // redeemed lately with the grant they made, and the answers the Mac is asked for (ADR-0194).
    var cloudBook: CloudClientBook?
    var cloud: CloudState = .off
    var codes: [CloudCode] = []
    var redeemed: [(digest: RemoteTokenDigest, grant: CloudGrantID, until: Date)] = []
    var consents: [CloudConsentID: PendingConsent] = [:]
    var consentSequence: UInt64 = 1
    var registrations: [Date] = []
    // Grants whose superseded refresh token came back, which the token request's answer ends.
    var replays: Set<CloudGrantID> = []
    let presentConsent: @Sendable () async -> Void
    private var serial: UInt64 = 0
    private var attachments: UInt64 = 0
    private var helpers = 0
    private var lastWake: ContinuousClock.Instant?
    private var expiring: Task<Void, Never>?
    // Hellos waiting for their token's session to open, which tests wait for.
    private(set) var hellosWaiting = 0

    public init(
        store: any RemoteStore, access: AgentAccess, launcher: any RemoteHelperLauncher, timing: Timing = Timing(),
        clock: any Clock<Duration> = ContinuousClock(), now: @escaping @Sendable () -> Date = { .now },
        machineNetworks: @escaping @Sendable () -> [IPRange] = { [] },
        sessionEnded: @escaping @Sendable (AgentSessionID) async -> Void = { _ in },
        presentConsent: @escaping @Sendable () async -> Void = {}, managed: ManagedPolicy = .unmanaged
    ) {
        self.managed = managed
        self.store = store
        self.access = access
        self.launcher = launcher
        self.timing = timing
        self.clock = clock
        self.now = now
        self.machineNetworks = machineNetworks
        ended = sessionEnded
        self.presentConsent = presentConsent
    }

    public func start() async {
        if needsHelper {
            await launcher.wake()
        }
    }

    // What Remote serves: the person's switches within the organization's.
    func currentSettings() throws -> RemoteSettings {
        managed.apply(to: try storedSettings())
    }

    private func storedSettings() throws -> RemoteSettings {
        if let settings { return settings }
        do {
            let loaded = try store.loadSettings()
            settings = loaded
            return loaded
        } catch {
            throw ServiceError.storageFailed("Remote's settings cannot be read: \(error)")
        }
    }

    private func tokens() throws -> RemoteTokenBook {
        if let book { return book }
        do {
            let loaded = try store.loadTokens()
            book = loaded
            return loaded
        } catch {
            throw ServiceError.storageFailed("Remote's tokens cannot be read: \(error)")
        }
    }

    private func changeTokens(_ body: (inout RemoteTokenBook) throws -> Void) throws {
        var changed = try tokens()
        try body(&changed)
        do {
            try store.saveTokens(changed)
        } catch {
            throw ServiceError.storageFailed("Remote's tokens cannot be saved: \(error)")
        }
        book = changed
    }

    func changed() {
        sequence += 1
    }

    // MARK: - The person's

    public func remoteStatus() async throws -> RemoteStatus {
        let book = try deviceBook()
        let settings = try currentSettings()
        var problem: String?
        var key: DeviceKeyProblem?
        if settings.network {
            switch network {
            case .failed(let reason): problem = reason
            case .keyRefused(let refused): (problem, key) = (refused.reason, refused)
            case .off, .starting, .listening, .localNetworkDenied: break
            }
        }
        let listening = settings.network && network.isListening && helpers > 0
        return RemoteStatus(
            settings: settings, tokens: try tokens().tokens.count,
            connections: sessions.values.compactMap(\.session).count, helperRunning: helpers > 0,
            networkListening: listening, networkProblem: problem,
            localNetworkDenied: listening && network == .localNetworkDenied, fingerprint: book.thisMac,
            deviceKey: key ?? outgoingKey, pairedMacs: book.paired.count, reachedMacs: book.reached.count,
            tailnet: settings.tailnet && helpers > 0 ? tailnet : .off,
            passkeys: book.passkeys.count, cloud: settings.cloudClients && helpers > 0 ? cloud : .off,
            cloudGrants: try cloudClients().grants.count)
    }

    // Applied before any await, so two clients' changes of different switches both stay. Turning on what the
    // organization turned off is refused, and its key named.
    public func changeRemoteSettings(_ change: RemoteSettingsChange) async throws -> RemoteStatus {
        if let key = managed.refusal(of: change) {
            throw ServiceError.managed(key, managed)
        }
        let stored = change.applied(to: try storedSettings())
        if change.cloudClients == true, !stored.tailnet {
            throw ServiceError.remoteUnavailable(
                "cloud clients sign in on the tailnet page: turn the browser at the tailnet name on first")
        }
        do {
            try store.saveSettings(stored)
        } catch {
            throw ServiceError.storageFailed("Remote's settings cannot be saved: \(error)")
        }
        let old = try currentSettings()
        settings = stored
        return try await serve(old: old, new: try currentSettings())
    }

    // The organization's keys changed: what they turned off stops at once, and what they gave back serves again
    // (ADR-0195).
    public func followManagedPolicy(_ policy: ManagedPolicy) async {
        guard let old = try? currentSettings() else {
            managed = policy
            return
        }
        managed = policy
        guard let new = try? currentSettings() else { return }
        _ = try? await serve(old: old, new: new)
    }

    // Turning Local or This Network off ends its sessions, so that no lease waits for a client that can't come back.
    private func serve(old: RemoteSettings, new: RemoteSettings) async throws -> RemoteStatus {
        if !new.network {
            network = .off
            pairing?.close()
            settlePairing()
        } else if !old.network {
            network = .starting
        }
        if !new.tailnet {
            tailnet = .off
            invites = [:]
        } else if !old.tailnet {
            tailnet = .starting
        }
        if !new.cloudClients {
            cloudClientsWentOff()
        } else if !old.cloudClients {
            cloud = .starting
        }
        changed()
        for (id, entry) in sessions {
            let wentOff =
                switch entry.credential {
                case .token: old.local && !new.local
                case .device: old.network && !new.network
                case .cloud: old.cloudClients && !new.cloudClients
                }
            if wentOff {
                await end(id, entry.lifecycle)
            }
        }
        if needsHelper, !old.servesAnything || helpers == 0 {
            await launcher.wake()
        }
        return try await remoteStatus()
    }

    public func remoteTokens() async throws -> [RemoteToken] {
        try tokens().tokens.map(\.token)
    }

    public func createRemoteToken(_ request: RemoteTokenRequest) async throws -> RemoteTokenCreated {
        let listed = try tokens().tokens.map(\.token)
        do {
            try request.check(against: listed)
        } catch {
            throw ServiceError.invalidInput(error.description)
        }
        let secret = RemoteTokenSecret.make()
        let created = now()
        let token = RemoteToken(
            name: request.name, profile: request.profile, createdAt: created,
            expiresAt: request.days.map { created.addingTimeInterval(TimeInterval($0) * 24 * 60 * 60) })
        try changeTokens { $0.tokens.append(RemoteTokenRecord(token: token, digest: secret.digest)) }
        return RemoteTokenCreated(token: token, secret: secret.text)
    }

    public func revokeRemoteToken(_ name: String) async throws {
        guard let index = try tokens().index(of: name) else {
            throw ServiceError.invalidInput(RemoteTokenProblem.noSuchToken(name).description)
        }
        let token = try tokens().tokens[index].token
        try changeTokens { $0.tokens.remove(at: index) }
        for (id, entry) in sessions where entry.credential == .token(token.id) {
            await end(id, entry.lifecycle)
        }
    }

    // A revoked or expired grant's sessions end with their leases, and its client's permissions go (ADR-0194).
    func endSessions(ofGrant grant: CloudGrantID) async {
        for (id, entry) in sessions where entry.credential == .cloud(grant) {
            await end(id, entry.lifecycle)
        }
        await access.forgetClients(withKeyPrefix: RemoteCredentialID.cloud(grant).clientKey)
    }

    // A paired Mac that goes takes its sessions, their leases and its clients' grants with it (ADR-0151 point 8).
    func endSessions(of device: RemoteDeviceID) async {
        for (id, entry) in sessions where entry.credential.device == device {
            await end(id, entry.lifecycle)
        }
        await access.forgetClients(withKeyPrefix: RemoteCredentialID.device(device, client: "").clientKey)
    }

    // A recovered holder is listed once its era and address are known.
    public func remoteConnections() async throws -> [RemoteConnection] {
        let names = Dictionary(try tokens().tokens.map { ($0.token.id, $0.token.name) }) { first, _ in first }
        return sessions.values.compactMap(\.session).sorted { $0.agent.startedAt < $1.agent.startedAt }.map { session in
            let token = session.info.credential.token
            return RemoteConnection(
                session: session.agent.id.description,
                client: token.flatMap { names[$0] } ?? session.agent.client.name, token: token,
                device: session.info.credential.device, grant: session.info.credential.grant, era: session.info.era,
                address: session.agent.remote?.address ?? "", reportedName: session.agent.client.reportedName,
                startedAt: session.agent.startedAt, attached: session.attachment != nil)
        }
    }

    // MARK: - The helper's

    public func helperHello(_ hello: RemoteHelperHello) async throws -> RemoteHelperState {
        if let fingerprint = hello.fingerprint, try deviceBook().thisMac != fingerprint {
            try changeDevices { $0.thisMac = fingerprint }
        }
        return try state()
    }

    public func helperState(after sequence: UInt64?, waiting wait: Duration) async throws -> RemoteHelperState {
        if let after = sequence, after <= self.sequence {
            applied = max(applied, after)
        }
        let deadline = ContinuousClock.now + wait
        // A sequence past this one's is an osmatesd before it: the helper learns the state at once.
        while let after = sequence, self.sequence == after, ContinuousClock.now < deadline {
            try await Task.sleep(for: timing.poll)
        }
        return try state()
    }

    private func state() throws -> RemoteHelperState {
        let settings = try currentSettings()
        let at = now()
        return RemoteHelperState(
            sequence: sequence, settings: settings, open: Set(sessions.filter { $0.value.isLive }.keys),
            detached: sessions.values.compactMap(\.session).filter { $0.attachment == nil && $0.info.era != .modern }
                .map {
                    RemoteDetachedSession(
                        id: $0.info.id, credential: $0.info.credential, era: $0.info.era,
                        address: $0.agent.remote?.address ?? "", mcpSession: $0.mcpSession, handoff: $0.handoff,
                        profile: $0.info.profile, client: $0.client)
                },
            paired: settings.network ? try deviceBook().paired : [],
            pairingUntil: settings.network ? pairing.flatMap { $0.isOpen(at: at) ? $0.expires : nil } : nil,
            machineNetworks: settings.network || settings.tailnet ? machineNetworks() : [],
            dials: dials.values.map(\.dial),
            keyRequest: keyRequest, thisMac: try deviceBook().thisMac,
            passkeys: settings.tailnet ? try deviceBook().passkeys.map(TailnetPasskey.init) : [],
            cloud: CloudHelperState(
                funnel: try cloudClients().funnel,
                grants: settings.cloudClients ? Set(try cloudClients().grants.map(\.grant.id)) : []))
    }

    // A new machine network is in the next state; while This Network or the Tailnet listener is on and a helper runs,
    // which listens or may start to with the state it has, the network's machines wait for it to follow that state, so
    // the listeners close their peers out before the first of them starts. A helper that doesn't within `closeOut`
    // fails their start (ADR-0151 point 2, ADR-0174).
    public func machineNetworksChanged() async throws {
        changed()
        let wanted = sequence
        let deadline = ContinuousClock.now + timing.closeOut
        while applied < wanted, helpers > 0, (try? currentSettings()).map({ $0.network || $0.tailnet }) == true {
            guard ContinuousClock.now < deadline else {
                throw ServiceError.remoteUnavailable(
                    "Remote's listeners didn't close out the machine's network in time, so the machine doesn't "
                        + "start: try again, or turn This Network and the browser at the tailnet name off")
            }
            try await Task.sleep(for: timing.poll)
        }
    }

    // The helper's own session to osmatesd began or ended; a helper gone while something is on comes back.
    public func helperConnected() {
        helpers += 1
    }

    public func helperEnded() async {
        helpers = max(0, helpers - 1)
        guard helpers == 0, needsHelper else { return }
        let clock = ContinuousClock()
        if let lastWake, clock.now - lastWake < timing.wakeEvery { return }
        lastWake = clock.now
        try? await Task.sleep(for: timing.wakePause)
        guard helpers == 0, needsHelper else { return }
        await launcher.wake()
    }

    var needsHelper: Bool {
        (try? currentSettings())?.servesAnything == true || !dials.isEmpty || keyRequest != nil
            || (try? cloudClients())?.funnel != nil
    }

    var helperRunning: Bool { helpers > 0 }

    public func checkRemoteToken(_ token: RemoteTokenDigest) async throws {
        _ = try accepted(.token(token))
    }

    // What a session opens with: the person's token, a paired Mac and the client it found above its command, or a
    // cloud client's grant.
    struct Holder {
        let credential: RemoteCredentialID
        let client: AgentClient
        let profile: AgentProfile
        let expiresAt: Date?
        let device: PairedMac?
        let token: RemoteToken?
        // The client the paired Mac found, before it is named under the Mac.
        var deviceClient: AgentClient? = nil
        var grant: CloudGrant? = nil
    }

    private func accepted(_ credential: RemoteCredential) throws -> Holder {
        switch credential {
        case .token(let digest):
            guard try currentSettings().local else {
                throw ServiceError.remoteUnavailable("Local is off on this Mac")
            }
            guard let record = try tokens().record(matching: digest), !record.token.hasExpired(at: now()) else {
                throw ServiceError.remoteTokenRefused
            }
            return holder(record.token)
        case .device(let id, let hello):
            let mac = try pairedMac(id)
            guard let hello = hello.checked else {
                throw ServiceError.deviceNotAllowed("the client it names is not a program's")
            }
            return holder(mac, hello)
        case .cloud(let digest):
            return holder(try cloudGrant(holding: digest))
        }
    }

    func holder(_ grant: CloudGrant) -> Holder {
        Holder(
            credential: .cloud(grant.id), client: grant.agentClient, profile: grant.profile, expiresAt: nil,
            device: nil, token: nil, grant: grant)
    }

    private func holder(_ token: RemoteToken) -> Holder {
        Holder(
            credential: .token(token.id), client: token.client, profile: token.profile, expiresAt: token.expiresAt,
            device: nil, token: token)
    }

    private func holder(_ mac: PairedMac, _ hello: DeviceMCPHello) -> Holder {
        Holder(
            credential: .device(mac.id, client: hello.client.key), client: AgentClient.onMac(hello.client, mac: mac),
            profile: hello.profile, expiresAt: nil, device: mac, token: nil, deviceClient: hello.client)
    }

    // A Mac paired with this one, while This Network is on.
    func pairedMac(_ id: RemoteDeviceID) throws -> PairedMac {
        guard !id.isPasskey else { throw ServiceError.deviceNotAllowed("a passkey isn't a paired Mac") }
        guard try currentSettings().network else {
            throw ServiceError.remoteUnavailable("This Network is off on this Mac")
        }
        guard let mac = try deviceBook().paired.first(where: { $0.id == id }) else {
            throw ServiceError.deviceNotAllowed("it isn't paired with this Mac")
        }
        return mac
    }

    public func open(_ hello: RemoteAgentHello) async throws -> (AgentSession, RemoteAgentSession, Attachment) {
        var holder = try accepted(hello.credential)
        // In an update the next helper can serve while the last one's hand-over still opens the token's session.
        while hello.era == .modern, let id = modernOpening(of: holder.credential) {
            await opened(id)
            holder = try accepted(hello.credential)
        }
        let origin = origin(of: holder, address: hello.address, era: hello.era)
        if let id = hello.resuming, let session = sessions[id]?.session {
            if session.info.credential == holder.credential, session.info.era == hello.era {
                return (session.agent, session.info, attach(id))
            }
        } else if let id = hello.resuming, let entry = sessions[id], entry.isRecovered,
            entry.credential == holder.credential
        {
            let session = try await restore(
                id, origin: origin, reportedName: hello.reportedName, client: Self.deviceClient(of: hello),
                profile: holder.profile)
            return (session.agent, session.info, attach(id))
        } else if hello.era == .modern {
            let shared = sessions.first {
                $0.value.credential == holder.credential && $0.value.session?.info.era == .modern
            }
            if let (id, entry) = shared, let session = entry.session {
                return (session.agent, session.info, attach(id))
            }
            // A 2026-07-28 client whose helper restarted with osmatesd comes back with its token alone.
            if let id = sessions.first(where: { $0.value.isRecovered && $0.value.credential == holder.credential })?
                .key
            {
                let session = try await restore(id, origin: origin, reportedName: hello.reportedName)
                return (session.agent, session.info, attach(id))
            }
        }
        // An older client's session is its Mcp-Session-Id's alone, and a paired Mac's command's its own; a 2026-07-28
        // client's goes on in a new one.
        if hello.resuming != nil, hello.era != .modern {
            throw ServiceError.remoteUnavailable("the session ended")
        }
        let id = RemoteSessionID()
        let lifecycle = begin(id, holder: holder, phase: .opening(Opening(era: hello.era)))
        let session = try await settle(id, lifecycle, holder: holder, origin: origin, reportedName: hello.reportedName)
        if let token = holder.token {
            try? changeTokens { book in
                if let index = book.tokens.firstIndex(where: { $0.token.id == token.id }) {
                    book.tokens[index].token.lastUsedAt = Date(
                        timeIntervalSince1970: now().timeIntervalSince1970.rounded(.down))
                }
            }
        }
        if let grant = holder.grant {
            grantUsed(grant.id)
        }
        return (session.agent, session.info, attach(id))
    }

    private static func deviceClient(of hello: RemoteAgentHello) -> AgentClient? {
        if case .device(_, let device) = hello.credential { device.checked?.client } else { nil }
    }

    private func origin(of holder: Holder, address: String, era: RemoteEra) -> RemoteOrigin {
        RemoteOrigin(
            listener: holder.device != nil ? .device : holder.grant != nil ? .funnel : .local, address: address,
            era: era, device: holder.device?.reference)
    }

    private func modernOpening(of credential: RemoteCredentialID) -> RemoteSessionID? {
        sessions.first { _, entry in
            guard entry.credential == credential, case .opening(let opening) = entry.phase else { return false }
            return !opening.ended && opening.era == .modern
        }?.key
    }

    // Returns once the id's opening has published its session or begun to end.
    private func opened(_ id: RemoteSessionID) async {
        hellosWaiting += 1
        defer { hellosWaiting -= 1 }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            guard case .opening(var opening) = sessions[id]?.phase else {
                continuation.resume()
                return
            }
            opening.waiters.append(continuation)
            sessions[id]?.phase = .opening(opening)
        }
    }

    // The token while Local is on and it is neither revoked nor expired; the paired Mac while This Network is on and it
    // stays paired, with the client it found, which a hand-over carries and a recovered holder gets back only from its
    // command's next connection.
    private func current(
        _ credential: RemoteCredentialID, client: AgentClient? = nil, profile: AgentProfile? = nil
    ) throws -> Holder {
        switch credential {
        case .token(let token):
            return holder(try currentToken(token))
        case .device(let device, let key):
            let mac = try pairedMac(device)
            guard let client, client.key == key else {
                throw ServiceError.remoteUnavailable("the session's client is unknown until its command connects again")
            }
            return Holder(
                credential: credential, client: AgentClient.onMac(client, mac: mac), profile: profile ?? .readOnly,
                expiresAt: nil, device: mac, token: nil, deviceClient: client)
        case .cloud(let grant):
            return holder(try currentGrant(grant))
        }
    }

    private func currentToken(_ token: RemoteTokenID) throws -> RemoteToken {
        guard (try? currentSettings())?.local == true else {
            throw ServiceError.remoteUnavailable("Local is off on this Mac")
        }
        guard let record = try? tokens().tokens.first(where: { $0.token.id == token }),
            !record.token.hasExpired(at: now())
        else { throw ServiceError.remoteTokenRefused }
        return record.token
    }

    private func begin(_ id: RemoteSessionID, holder: Holder, phase: Phase) -> UInt64 {
        begin(id, credential: holder.credential, expiresAt: holder.expiresAt, phase: phase)
    }

    private func begin(_ id: RemoteSessionID, credential: RemoteCredentialID, expiresAt: Date?, phase: Phase) -> UInt64
    {
        serial += 1
        sessions[id] = Entry(lifecycle: serial, credential: credential, expiresAt: expiresAt, phase: phase)
        followExpiry()
        return serial
    }

    // Opens the agent session unless it ended, Local went off or the token went meanwhile; then it ends there, once.
    private func settle(
        _ id: RemoteSessionID, _ lifecycle: UInt64, holder: Holder, origin: RemoteOrigin, reportedName: String?
    ) async throws -> Session {
        let agent: AgentSession
        let settled: Opening
        do {
            agent = try await access.openRemoteSession(
                id, client: holder.client, profile: holder.profile, transport: holder.device == nil ? .http : .device,
                origin: origin, reportedName: reportedName)
            _ = try current(holder.credential, client: holder.deviceClient, profile: holder.profile)
            guard let entry = sessions[id], entry.lifecycle == lifecycle, case .opening(let opening) = entry.phase,
                !opening.ended
            else { throw ServiceError.remoteUnavailable("the session ended") }
            settled = opening
        } catch {
            await finish(id, lifecycle)
            throw error
        }
        changed()
        let session = Session(
            agent: agent,
            info: RemoteAgentSession(
                id: id, credential: holder.credential, profile: agent.profile, era: origin.era, opened: sequence,
                expiresAt: holder.expiresAt),
            client: holder.deviceClient, mcpSession: settled.handed?.mcpSession, handoff: settled.handed?.handoff)
        sessions[id]?.phase = .open(session)
        for waiter in settled.waiters {
            waiter.resume()
        }
        return session
    }

    private func attach(_ id: RemoteSessionID) -> Attachment {
        attachments += 1
        let number = attachments
        update(id) { $0.attachment = number }
        stopCountdown(id)
        return Attachment(session: id, number: number)
    }

    private func update(_ id: RemoteSessionID, _ body: (inout Session) -> Void) {
        guard case .open(var session) = sessions[id]?.phase else { return }
        body(&session)
        sessions[id]?.phase = .open(session)
    }

    // The helper's XPC session that held it ended: the session waits 2 minutes for the next helper.
    public func attachmentEnded(_ attachment: Attachment) {
        let id = attachment.session
        guard sessions[id]?.session?.attachment == attachment.number else { return }
        update(id) { $0.attachment = nil }
        wait(id, for: timing.detached)
        changed()
    }

    private func wait(_ id: RemoteSessionID, for limit: Duration) {
        guard sessions[id] != nil else { return }
        stopCountdown(id)
        serial += 1
        let number = serial
        let task = clock.countdown(limit) { [weak self] in
            await self?.timeUp(id, number)
        }
        sessions[id]?.countdown = Countdown(number: number, task: task)
    }

    private func stopCountdown(_ id: RemoteSessionID) {
        sessions[id]?.countdown?.task.cancel()
        sessions[id]?.countdown = nil
    }

    // A countdown that an attachment, a later wait or another lifecycle replaced ends nothing.
    private func timeUp(_ id: RemoteSessionID, _ number: UInt64) async {
        guard let entry = sessions[id], entry.countdown?.number == number else { return }
        await end(id, entry.lifecycle)
    }

    // Sessions this osmatesd does not have yet open again here and wait for the next helper (ADR-0150 point 9). A
    // paired Mac's comes here too when its connection was cut, for its command to take back (ADR-0151 point 6).
    public func handOff(_ handed: [RemoteDetachedSession]) async throws {
        for detached in handed {
            let device = detached.credential.device.flatMap { try? pairedMac($0) }
            let listener: RemoteOrigin.Listener =
                switch detached.credential {
                case .token: .local
                case .device: .device
                case .cloud: .funnel
                }
            let origin = RemoteOrigin(
                listener: listener, address: detached.address, era: detached.era, device: device?.reference)
            guard let entry = sessions[detached.id] else {
                await adopt(detached, origin: origin)
                continue
            }
            guard entry.credential == detached.credential else { continue }
            switch entry.phase {
            case .recovered:
                _ = try? await restore(
                    detached.id, origin: origin, reportedName: nil, handed: detached, client: detached.client,
                    profile: detached.profile)
            case .opening(var opening) where !opening.ended && opening.era == detached.era:
                opening.handed = detached
                sessions[detached.id]?.phase = .opening(opening)
            case .open(let session) where session.info.era == detached.era:
                update(detached.id) {
                    $0.mcpSession = detached.mcpSession
                    $0.handoff = detached.handoff
                }
            case .opening, .open, .ending:
                break
            }
        }
        changed()
    }

    // Found by a restarted osmatesd, maybe again: waits 2 minutes for a helper, or ends at once without its token or
    // its paired Mac. A paired Mac's opens again only with the client its command's next connection names.
    public func keep(_ id: RemoteSessionID, clientKey: String) async {
        guard sessions[id] == nil else { return }
        guard let credential = RemoteCredentialID(clientKey: clientKey) else { return await ended(.remote(id)) }
        let expiresAt: Date?
        switch credential {
        case .token(let token):
            guard let found = try? currentToken(token) else { return await ended(.remote(id)) }
            expiresAt = found.expiresAt
        case .device(let device, _):
            guard (try? pairedMac(device)) != nil else { return await ended(.remote(id)) }
            expiresAt = nil
        case .cloud(let grant):
            guard (try? currentGrant(grant)) != nil else { return await ended(.remote(id)) }
            expiresAt = nil
        }
        _ = begin(id, credential: credential, expiresAt: expiresAt, phase: .recovered)
        wait(id, for: timing.detached)
        changed()
    }

    // A recovered holder keeps its id and token, and a hand-over's the rest of its 2 minutes.
    private func restore(
        _ id: RemoteSessionID, origin: RemoteOrigin, reportedName: String?, handed: RemoteDetachedSession? = nil,
        client: AgentClient? = nil, profile: AgentProfile? = nil
    ) async throws -> Session {
        guard let entry = sessions[id], entry.isRecovered else {
            throw ServiceError.remoteUnavailable("the session ended")
        }
        sessions[id]?.phase = .opening(Opening(era: origin.era, handed: handed))
        if handed == nil {
            stopCountdown(id)
        }
        let holder: Holder
        do {
            holder = try current(entry.credential, client: client, profile: profile)
        } catch {
            await finish(id, entry.lifecycle)
            throw error
        }
        return try await settle(id, entry.lifecycle, holder: holder, origin: origin, reportedName: reportedName)
    }

    private func adopt(_ detached: RemoteDetachedSession, origin: RemoteOrigin) async {
        let id = detached.id
        guard let holder = try? current(detached.credential, client: detached.client, profile: detached.profile) else {
            await ended(.remote(id))
            return
        }
        let lifecycle = begin(id, holder: holder, phase: .opening(Opening(era: origin.era, handed: detached)))
        guard (try? await settle(id, lifecycle, holder: holder, origin: origin, reportedName: nil)) != nil else {
            return
        }
        wait(id, for: timing.detached)
    }

    public func endRemoteSession(_ id: RemoteSessionID) async throws {
        await end(id)
    }

    // Ends the id's lifecycle, or nothing when a later one than `lifecycle` has the id.
    private func end(_ id: RemoteSessionID, _ lifecycle: UInt64? = nil) async {
        guard let entry = sessions[id], lifecycle.map({ $0 == entry.lifecycle }) ?? true else { return }
        switch entry.phase {
        case .recovered, .open:
            await finish(id, entry.lifecycle)
        case .opening(var opening) where !opening.ended:
            opening.ended = true
            sessions[id]?.phase = .opening(opening)
            stopCountdown(id)
            changed()
        case .opening, .ending:
            break
        }
    }

    // The agent session and leases of a lifecycle end once, and only then is its id free again.
    private func finish(_ id: RemoteSessionID, _ lifecycle: UInt64) async {
        guard let entry = sessions[id], entry.lifecycle == lifecycle else { return }
        if case .ending = entry.phase { return }
        stopCountdown(id)
        sessions[id]?.phase = .ending
        if case .opening(let opening) = entry.phase {
            for waiter in opening.waiters {
                waiter.resume()
            }
        }
        changed()
        await access.endSession(.remote(id))
        await ended(.remote(id))
        if sessions[id]?.lifecycle == lifecycle {
            sessions[id] = nil
        }
    }

    // A session ends when its token expires, with its grants, questions and leases (ADR-0150 point 7).
    private func followExpiry() {
        expiring?.cancel()
        guard let first = sessions.values.filter(\.isLive).compactMap(\.expiresAt).min() else {
            expiring = nil
            return
        }
        let wait = min(timing.expiryCheck, .seconds(max(0, first.timeIntervalSince(now()))))
        expiring = Task { [weak self] in
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled else { return }
            await self?.endExpired()
        }
    }

    private func endExpired() async {
        let at = now()
        for (id, entry) in sessions where entry.expiresAt.map({ at >= $0 }) == true {
            await end(id, entry.lifecycle)
        }
        followExpiry()
    }
}

extension Clock where Duration == Swift.Duration {
    // The deadline is taken when the wait starts, not when its task runs.
    fileprivate func countdown(
        _ limit: Duration, then body: @escaping @Sendable () async -> Void
    ) -> Task<Void, Never> {
        let deadline = now.advanced(by: limit)
        return Task {
            try? await sleep(until: deadline, tolerance: nil)
            guard !Task.isCancelled else { return }
            await body()
        }
    }
}
