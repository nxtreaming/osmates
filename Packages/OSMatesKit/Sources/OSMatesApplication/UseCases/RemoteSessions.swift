import Foundation
import OSMatesDomain

// A token is the connection the person allowed; a session outlives its helper by 2 minutes (ADR-0150).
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

        public init(
            detached: Duration = .seconds(120), poll: Duration = .milliseconds(100), wakePause: Duration = .seconds(2),
            wakeEvery: Duration = .seconds(10), expiryCheck: Duration = .seconds(60)
        ) {
            self.detached = detached
            self.poll = poll
            self.wakePause = wakePause
            self.wakeEvery = wakeEvery
            self.expiryCheck = expiryCheck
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
        let token: RemoteTokenID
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
        var attachment: UInt64?
        var mcpSession: String?
        var handoff: Data?
    }

    // The wait for a helper; only the latest one of the entry ends it.
    private struct Countdown {
        let number: UInt64
        let task: Task<Void, Never>
    }

    private let store: any RemoteStore
    private let access: AgentAccess
    private let launcher: any RemoteHelperLauncher
    private let timing: Timing
    // Counts a session's wait for a helper.
    private let clock: any Clock<Duration>
    private let now: @Sendable () -> Date
    // The supervisor ends the session's leases and marks its snapshots, as for a process that exited.
    private let ended: @Sendable (AgentSessionID) async -> Void
    private var settings: RemoteSettings?
    private var book: RemoteTokenBook?
    private var sessions: [RemoteSessionID: Entry] = [:]
    private var sequence: UInt64 = 1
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
        sessionEnded: @escaping @Sendable (AgentSessionID) async -> Void = { _ in }
    ) {
        self.store = store
        self.access = access
        self.launcher = launcher
        self.timing = timing
        self.clock = clock
        self.now = now
        ended = sessionEnded
    }

    public func start() async {
        if (try? currentSettings())?.servesAnything == true {
            await launcher.wake()
        }
    }

    private func currentSettings() throws -> RemoteSettings {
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

    private func changed() {
        sequence += 1
    }

    // MARK: - The person's

    public func remoteStatus() async throws -> RemoteStatus {
        RemoteStatus(
            settings: try currentSettings(), tokens: try tokens().tokens.count,
            connections: sessions.values.compactMap(\.session).count, helperRunning: helpers > 0)
    }

    // Turning Local off ends its sessions, so that no lease waits for a client that can't come back.
    public func setRemoteSettings(_ new: RemoteSettings) async throws -> RemoteStatus {
        let old = try currentSettings()
        do {
            try store.saveSettings(new)
        } catch {
            throw ServiceError.storageFailed("Remote's settings cannot be saved: \(error)")
        }
        settings = new
        changed()
        if old.local, !new.local {
            for (id, entry) in sessions {
                await end(id, entry.lifecycle)
            }
        }
        if new.servesAnything, !old.servesAnything || helpers == 0 {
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
        for (id, entry) in sessions where entry.token == token.id {
            await end(id, entry.lifecycle)
        }
    }

    // A recovered holder is listed once its era and address are known.
    public func remoteConnections() async throws -> [RemoteConnection] {
        let names = Dictionary(try tokens().tokens.map { ($0.token.id, $0.token.name) }) { first, _ in first }
        return sessions.values.compactMap(\.session).sorted { $0.agent.startedAt < $1.agent.startedAt }.map { session in
            RemoteConnection(
                session: session.agent.id.description, token: session.info.token,
                tokenName: names[session.info.token] ?? session.info.token.rawValue, era: session.info.era,
                address: session.agent.remote?.address ?? "", reportedName: session.agent.client.reportedName,
                startedAt: session.agent.startedAt, attached: session.attachment != nil)
        }
    }

    // MARK: - The helper's

    public func helperHello() async throws -> RemoteHelperState {
        try state()
    }

    public func helperState(after sequence: UInt64?, waiting wait: Duration) async throws -> RemoteHelperState {
        let deadline = ContinuousClock.now + wait
        // A sequence past this one's is an osmatesd before it: the helper learns the state at once.
        while let after = sequence, self.sequence == after, ContinuousClock.now < deadline {
            try await Task.sleep(for: timing.poll)
        }
        return try state()
    }

    private func state() throws -> RemoteHelperState {
        RemoteHelperState(
            sequence: sequence, settings: try currentSettings(), open: Set(sessions.filter { $0.value.isLive }.keys),
            detached: sessions.values.compactMap(\.session).filter { $0.attachment == nil && $0.info.era == .legacy }
                .map {
                    RemoteDetachedSession(
                        id: $0.info.id, token: $0.info.token, era: $0.info.era, address: $0.agent.remote?.address ?? "",
                        mcpSession: $0.mcpSession, handoff: $0.handoff)
                })
    }

    // The helper's own session to osmatesd began or ended; a helper gone while something is on comes back.
    public func helperConnected() {
        helpers += 1
    }

    public func helperEnded() async {
        helpers = max(0, helpers - 1)
        guard helpers == 0, (try? currentSettings())?.servesAnything == true else { return }
        let clock = ContinuousClock()
        if let lastWake, clock.now - lastWake < timing.wakeEvery { return }
        lastWake = clock.now
        try? await Task.sleep(for: timing.wakePause)
        guard helpers == 0, (try? currentSettings())?.servesAnything == true else { return }
        await launcher.wake()
    }

    public func checkRemoteToken(_ token: RemoteTokenDigest) async throws {
        _ = try accepted(token)
    }

    private func accepted(_ token: RemoteTokenDigest) throws -> RemoteToken {
        guard try currentSettings().local else {
            throw ServiceError.remoteUnavailable("Local is off on this Mac")
        }
        guard let record = try tokens().record(matching: token), !record.token.hasExpired(at: now()) else {
            throw ServiceError.remoteTokenRefused
        }
        return record.token
    }

    public func open(_ hello: RemoteAgentHello) async throws -> (AgentSession, RemoteAgentSession, Attachment) {
        var token = try accepted(hello.token)
        // In an update the next helper can serve while the last one's hand-over still opens the token's session.
        while hello.era == .modern, let id = modernOpening(of: token.id) {
            await opened(id)
            token = try accepted(hello.token)
        }
        let origin = RemoteOrigin(listener: .local, address: hello.address, era: hello.era)
        if let id = hello.resuming, let session = sessions[id]?.session {
            if session.info.token == token.id, session.info.era == hello.era {
                return (session.agent, session.info, attach(id))
            }
        } else if let id = hello.resuming, let entry = sessions[id], entry.isRecovered, entry.token == token.id {
            let session = try await restore(id, origin: origin, reportedName: hello.reportedName)
            return (session.agent, session.info, attach(id))
        } else if hello.era == .modern {
            let shared = sessions.first { $0.value.token == token.id && $0.value.session?.info.era == .modern }
            if let (id, entry) = shared, let session = entry.session {
                return (session.agent, session.info, attach(id))
            }
            // A 2026-07-28 client whose helper restarted with osmatesd comes back with its token alone.
            if let id = sessions.first(where: { $0.value.isRecovered && $0.value.token == token.id })?.key {
                let session = try await restore(id, origin: origin, reportedName: hello.reportedName)
                return (session.agent, session.info, attach(id))
            }
        }
        // An older client's session is its Mcp-Session-Id's alone; a 2026-07-28 client's goes on in a new one.
        if hello.resuming != nil, hello.era == .legacy {
            throw ServiceError.remoteUnavailable("the session ended")
        }
        let id = RemoteSessionID()
        let lifecycle = begin(id, token: token, phase: .opening(Opening(era: hello.era)))
        let session = try await settle(id, lifecycle, token: token, origin: origin, reportedName: hello.reportedName)
        try? changeTokens { book in
            if let index = book.tokens.firstIndex(where: { $0.token.id == token.id }) {
                book.tokens[index].token.lastUsedAt = Date(
                    timeIntervalSince1970: now().timeIntervalSince1970.rounded(.down))
            }
        }
        return (session.agent, session.info, attach(id))
    }

    private func modernOpening(of token: RemoteTokenID) -> RemoteSessionID? {
        sessions.first { _, entry in
            guard entry.token == token, case .opening(let opening) = entry.phase else { return false }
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

    // The token while Local is on and it is neither revoked nor expired.
    private func current(_ token: RemoteTokenID) throws -> RemoteToken {
        guard (try? currentSettings())?.local == true else {
            throw ServiceError.remoteUnavailable("Local is off on this Mac")
        }
        guard let record = try? tokens().tokens.first(where: { $0.token.id == token }),
            !record.token.hasExpired(at: now())
        else { throw ServiceError.remoteTokenRefused }
        return record.token
    }

    private func begin(_ id: RemoteSessionID, token: RemoteToken, phase: Phase) -> UInt64 {
        serial += 1
        sessions[id] = Entry(lifecycle: serial, token: token.id, expiresAt: token.expiresAt, phase: phase)
        followExpiry()
        return serial
    }

    // Opens the agent session unless it ended, Local went off or the token went meanwhile; then it ends there, once.
    private func settle(
        _ id: RemoteSessionID, _ lifecycle: UInt64, token: RemoteToken, origin: RemoteOrigin, reportedName: String?
    ) async throws -> Session {
        let agent: AgentSession
        let settled: Opening
        do {
            agent = try await access.openRemoteSession(id, token: token, origin: origin, reportedName: reportedName)
            _ = try current(token.id)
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
                id: id, token: token.id, profile: token.profile, era: origin.era, opened: sequence,
                expiresAt: token.expiresAt),
            mcpSession: settled.handed?.mcpSession, handoff: settled.handed?.handoff)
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

    // Sessions this osmatesd does not have yet open again here and wait for the next helper (ADR-0150 point 9).
    public func handOff(_ handed: [RemoteDetachedSession]) async throws {
        for detached in handed {
            let origin = RemoteOrigin(listener: .local, address: detached.address, era: detached.era)
            guard let entry = sessions[detached.id] else {
                await adopt(detached, origin: origin)
                continue
            }
            guard entry.token == detached.token else { continue }
            switch entry.phase {
            case .recovered:
                _ = try? await restore(detached.id, origin: origin, reportedName: nil, handed: detached)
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

    // Found by a restarted osmatesd, maybe again: waits 2 minutes for a helper, or ends at once without its token.
    public func keep(_ id: RemoteSessionID, clientKey: String) async {
        guard sessions[id] == nil else { return }
        guard clientKey.hasPrefix(AgentClient.remoteKeyPrefix),
            let tokenID = RemoteTokenID(String(clientKey.dropFirst(AgentClient.remoteKeyPrefix.count))),
            let token = try? current(tokenID)
        else {
            await ended(.remote(id))
            return
        }
        _ = begin(id, token: token, phase: .recovered)
        wait(id, for: timing.detached)
        changed()
    }

    // A recovered holder keeps its id and token, and a hand-over's the rest of its 2 minutes.
    private func restore(
        _ id: RemoteSessionID, origin: RemoteOrigin, reportedName: String?, handed: RemoteDetachedSession? = nil
    ) async throws -> Session {
        guard let entry = sessions[id], entry.isRecovered else {
            throw ServiceError.remoteUnavailable("the session ended")
        }
        sessions[id]?.phase = .opening(Opening(era: origin.era, handed: handed))
        if handed == nil {
            stopCountdown(id)
        }
        let token: RemoteToken
        do {
            token = try current(entry.token)
        } catch {
            await finish(id, entry.lifecycle)
            throw error
        }
        return try await settle(id, entry.lifecycle, token: token, origin: origin, reportedName: reportedName)
    }

    private func adopt(_ detached: RemoteDetachedSession, origin: RemoteOrigin) async {
        let id = detached.id
        guard let token = try? current(detached.token) else {
            await ended(.remote(id))
            return
        }
        let lifecycle = begin(id, token: token, phase: .opening(Opening(era: origin.era, handed: detached)))
        guard (try? await settle(id, lifecycle, token: token, origin: origin, reportedName: nil)) != nil else { return }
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
