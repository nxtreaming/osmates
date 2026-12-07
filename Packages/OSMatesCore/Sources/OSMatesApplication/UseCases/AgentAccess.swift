import Foundation
import OSMatesDomain
import Synchronization

// Who agents' sessions are, what the person granted their clients and the questions for the person, in osmatesd
// (ADR-0077). Nothing waits here for the person: a call that needs an answer gets its question at once.
public actor AgentAccess {
    public struct Timing: Sendable {
        // An app that asked for questions this recently is taken to be waiting for the next.
        public var appWaiting: Duration
        // How often waits for questions and answers look again.
        public var poll: Duration

        public init(appWaiting: Duration = .seconds(40), poll: Duration = .milliseconds(100)) {
            self.appWaiting = appWaiting
            self.poll = poll
        }
    }

    private struct Refusal: Hashable {
        var client: String
        var target: PermissionTarget
    }

    // A question answered for one operation, which the session's next try of it uses up.
    private struct OneTime: Hashable {
        var session: AgentSessionID
        var subject: ApprovalSubject
    }

    // What a session started, which only it follows, feeds, signals and cancels, whichever connection asks (ADR-0143),
    // and the ids of the element reads it got, the last of each machine, which only it compares with (ADR-0142).
    private struct SessionWork {
        var processes: Set<String> = []
        var jobs: Set<JobID> = []
        var reads: [VirtualMachineID: [String]] = [:]
    }

    private struct Ending {
        var handler: @Sendable (AgentSession) async -> Void = { _ in }
    }

    private let store: any PermissionStore
    private let identities: any CodeIdentityReader
    private let processes: any ProcessMonitor
    private let presenter: any ApprovalPresenter
    private let files: any HostFileSystem
    private let library: MachineLibrary
    // The signing identifier of OSMates' command-line tool, the only program that opens agents' sessions.
    private let commandLineIdentifier: String
    private let locator: ClientLocator
    private let timing: Timing
    private let now: @Sendable () -> Date
    private var loaded: PermissionBook?
    private var sessions: [AgentSessionID: AgentSession] = [:]
    private var work: [AgentSessionID: SessionWork] = [:]
    // In a struct: a Debug build re-wraps a closure that is a Mutex's whole value at each withLock.
    private let ended = Mutex(Ending())
    private var sessionGrants: [PermissionGrant] = []
    private var questions: [ApprovalID: ApprovalRequest] = [:]
    private var lastSequence: UInt64 = 0
    // Until when, and which scopes; nil refuses everything on the target.
    private var refusals: [Refusal: (until: Date, scopes: Set<AgentScope>?)] = [:]
    private var oneTime: Set<OneTime> = []
    private var lastAppPoll: ContinuousClock.Instant?
    // The store's saves block on the drive inside the actor, so it runs on a queue, off the cooperative pool.
    private let queue = DispatchSerialQueue(label: "com.osmates.agent-access", qos: .userInitiated)

    public nonisolated var unownedExecutor: UnownedSerialExecutor {
        queue.asUnownedSerialExecutor()
    }

    // `loginShells` are the shells(5) the walk to a client passes (ADR-0143).
    public init(
        store: any PermissionStore, identities: any CodeIdentityReader, processes: any ProcessMonitor,
        presenter: any ApprovalPresenter, files: any HostFileSystem, library: MachineLibrary,
        commandLineIdentifier: String, loginShells: @escaping @Sendable () -> Set<String> = { [] },
        timing: Timing = Timing(),
        now: @escaping @Sendable () -> Date = { .now }
    ) {
        self.store = store
        self.identities = identities
        self.processes = processes
        self.presenter = presenter
        self.files = files
        self.library = library
        self.commandLineIdentifier = commandLineIdentifier
        locator = ClientLocator(processes: processes, identities: identities, loginShells: loginShells)
        self.timing = timing
        self.now = now
    }

    // Called once for each session that ends, after its grants and questions went: osmatesd closes its input, its
    // recordings and its trail records there. Set before any session can open, so none ends unseen.
    public nonisolated func whenSessionEnds(_ handler: @escaping @Sendable (AgentSession) async -> Void) {
        ended.withLock { $0.handler = handler }
    }

    private func book() throws -> PermissionBook {
        if let loaded { return loaded }
        do {
            let book = try store.load()
            loaded = book
            return book
        } catch {
            throw ServiceError.storageFailed("The permissions cannot be read: \(error)")
        }
    }

    private func change(_ body: (inout PermissionBook) throws -> Void) throws {
        var book = try book()
        try body(&book)
        do {
            try store.save(book)
        } catch {
            throw ServiceError.storageFailed("The permissions cannot be saved: \(error)")
        }
        loaded = book
    }

    // MARK: - Sessions

    // A restarted osmatesd learns it again from the same hello; the CLI's service vouches for the sender (ADR-0093).
    // `osmates mcp` is its own session; `osmates agent` finds its client's, which its first command opens and every
    // later one shares (ADR-0143). `isNew` is true for the hello that opened it.
    public func openSession(_ hello: AgentSessionHello) throws -> (session: AgentSession, isNew: Bool) {
        guard let caller = processes.owner(hello.processIdentifier) else {
            throw ServiceError.invalidInput(
                "Process \(hello.processIdentifier) does not run, so it opens no agent's session.")
        }
        guard identities.signature(of: caller)?.identifier == commandLineIdentifier else {
            throw ServiceError.invalidInput(
                "Process \(hello.processIdentifier) is not OSMates' command-line tool, so it opens no agent's session.")
        }
        let session: AgentSession
        switch hello.kind {
        case .mcp(let profile, let reportedName):
            if let open = sessions[.process(caller)] { return (open, false) }
            let client = locator.locate(from: caller, reportedName: reportedName).client
            session = AgentSession(
                id: .process(caller), client: client, profile: profile, transport: .mcp, startedAt: now())
        case .command:
            let (client, found) = locator.locate(from: caller)
            guard let process = found, sessions[.process(process)].map({ $0.transport == .command }) ?? true else {
                throw ServiceError.notPermitted(
                    PermissionDenial(operation: "an agent's session", reason: .unidentifiedClient))
            }
            if let open = sessions[.process(process)] { return (open, false) }
            session = AgentSession(
                id: .process(process), client: client, profile: .full, transport: .command, startedAt: now())
        }
        try change { $0.saw(session.client, at: now()) }
        sessions[session.id] = session
        if let process = session.id.process {
            processes.watch(process) { [weak self] in
                Task { await self?.endSession(session.id) }
            }
        }
        return (session, true)
    }

    // Ends when RemoteSessions says (ADR-0150 point 9): a token's client over HTTP, or a paired Mac's client from its
    // `osmates mcp --mac` (ADR-0151 point 6).
    public func openRemoteSession(
        _ id: RemoteSessionID, client: AgentClient, profile: AgentProfile, transport: AgentSession.Transport,
        origin: RemoteOrigin, reportedName: String?
    ) throws -> AgentSession {
        if let open = sessions[.remote(id)] { return open }
        var client = client
        if let reportedName {
            client.reportedName = GuestText.printable(reportedName)
        }
        let session = AgentSession(
            id: .remote(id), client: client, profile: profile, transport: transport, startedAt: now(), remote: origin)
        try change { $0.saw(client, at: now()) }
        sessions[session.id] = session
        return session
    }

    // An unpaired Mac's clients lose what the person granted them, their refusals and their profiles here.
    public func forgetClients(withKeyPrefix prefix: String) async {
        guard prefix.hasPrefix(AgentClient.remoteKeyPrefix), prefix.count > AgentClient.remoteKeyPrefix.count else {
            return
        }
        sessionGrants.removeAll { $0.clientKey.hasPrefix(prefix) }
        refusals = refusals.filter { !$0.key.client.hasPrefix(prefix) }
        try? change { book in
            book.grants.removeAll { $0.clientKey.hasPrefix(prefix) }
            book.clients.removeAll { $0.client.key.hasPrefix(prefix) }
        }
    }

    // The program above `osmates mcp --mac`, found as for `osmates mcp`, which a paired Mac's session names; nil
    // unless the process runs and is OSMates' command-line tool (ADR-0151 point 6).
    public nonisolated func clientAbove(_ processIdentifier: Int32) -> AgentClient? {
        guard let process = processes.owner(processIdentifier),
            identities.signature(of: process)?.identifier == commandLineIdentifier
        else { return nil }
        return locator.locate(from: process, reportedName: nil).client
    }

    public func session(_ id: AgentSessionID) -> AgentSession? {
        sessions[id]
    }

    // The program above a command, found as for `osmates mcp` but for the audit trail only: nothing is saved and no
    // session opens (ADR-0098 point 3). Nil unless the process runs and is OSMates' command-line tool.
    public nonisolated func commandLineClient(_ processIdentifier: Int32) -> (
        process: MachineOwner, client: AgentClient
    )? {
        guard let process = processes.owner(processIdentifier),
            identities.signature(of: process)?.identifier == commandLineIdentifier
        else { return nil }
        return (process, locator.client(of: process, reportedName: nil))
    }

    // A process session ends with its process; a remote one when RemoteSessions ends it.
    public func endSession(_ id: AgentSessionID) async {
        guard let session = sessions.removeValue(forKey: id) else { return }
        work[id] = nil
        sessionGrants.removeAll { $0.session == id }
        oneTime = oneTime.filter { $0.session != id }
        for (question, asked) in questions where asked.session == id && asked.state == .pending {
            answered(question, .expired)
        }
        let ended = ended.withLock { $0.handler }
        await ended(session)
    }

    // MARK: - What a session started

    // What a session that ended meanwhile started stays nobody's.
    public func started(_ process: String, on machine: VirtualMachineID, by session: AgentSession) {
        guard sessions[session.id] != nil else { return }
        work[session.id, default: SessionWork()].processes.insert("\(machine)/\(process)")
    }

    public func owns(_ process: String, on machine: VirtualMachineID, by session: AgentSession) -> Bool {
        work[session.id]?.processes.contains("\(machine)/\(process)") ?? false
    }

    public func started(_ job: JobID, by session: AgentSession) {
        guard sessions[session.id] != nil else { return }
        work[session.id, default: SessionWork()].jobs.insert(job)
    }

    public func owns(_ job: JobID, by session: AgentSession) -> Bool {
        work[session.id]?.jobs.contains(job) ?? false
    }

    public func received(read: String, on machine: VirtualMachineID, by session: AgentSession) {
        guard sessions[session.id] != nil else { return }
        var reads = work[session.id]?.reads[machine] ?? []
        reads.append(read)
        work[session.id, default: SessionWork()].reads[machine] = Array(reads.suffix(AccessibilityReadLimits.kept))
    }

    public func got(read: String, on machine: VirtualMachineID, by session: AgentSession) -> Bool {
        work[session.id]?.reads[machine]?.contains(read) ?? false
    }

    // The narrower of the session's own profile and the one the person set for its client, read at each call
    // (ADR-0143).
    private func profile(of session: AgentSession) throws -> AgentProfile {
        min(session.profile, try book().profile(of: session.client.key) ?? .full)
    }

    // MARK: - Authorizing an agent's operations

    // Throws the question asked now, which the same call finds again; nil `facts` are looked up for its text.
    public func authorize(
        _ operation: AgentOperation, for session: AgentSession, on facts: MachineFacts?
    ) async throws {
        guard sessions[session.id] != nil else {
            throw ServiceError.notPermitted(
                PermissionDenial(operation: Self.describe(operation, facts), reason: .sessionEnded))
        }
        var facts = facts
        if facts == nil, let id = operation.machine {
            facts = await self.facts(of: id)
        }
        let profile = try profile(of: session)
        guard profile.allows(operation.kind) else {
            throw ServiceError.notPermitted(
                PermissionDenial(operation: Self.describe(operation, facts), reason: .profile(profile)))
        }
        guard let target = operation.target else { return }
        let client = session.client
        try checkRefusal(client: client.key, target: target, scopes: operation.scopes)
        var question = try await needs(operation, of: session, on: facts)
        // A machine's shares add host_transfer, which a refusal may hold.
        if case .grant(let grant) = question {
            try checkRefusal(client: client.key, target: target, scopes: grant.needed)
        }
        if question == nil, let subject = operation.question {
            question = try await perOperation(subject, of: session)
        }
        guard let question else { return }
        throw ServiceError.approvalPending(try await ask(question, for: session))
    }

    private func checkRefusal(client: String, target: PermissionTarget, scopes: Set<AgentScope>) throws {
        let key = Refusal(client: client, target: target)
        guard let refusal = refusals[key] else { return }
        let until = refusal.until
        guard now() < until else {
            refusals[key] = nil
            return
        }
        if let refused = refusal.scopes, refused.isDisjoint(with: scopes) { return }
        let summary = questions.values.filter { $0.client.key == client && $0.subject.target == target }
            .max { $0.sequence < $1.sequence }?.subject.summary
        throw ServiceError.approvalRefused(summary ?? "use it", until: until)
    }

    // The question the operation's scopes need, nil when the client has them.
    private func needs(_ operation: AgentOperation, of session: AgentSession, on facts: MachineFacts?) async throws
        -> ApprovalSubject?
    {
        guard let target = operation.target else { return nil }
        let client = session.client
        if case .machine(let id) = target, try waitsForConfirmation(client: client.key, machine: id) {
            return .useAgain(machine: id, name: facts?.name ?? id.description)
        }
        let held = try await heldScopes(of: session, on: target, facts: facts)
        if operation.kind == .control {
            guard !held.scopes.subtracting([.observe, .network]).isEmpty else {
                throw ServiceError.notPermitted(
                    PermissionDenial(operation: facts?.name ?? "this machine", reason: .nothingToControl))
            }
            return nil
        }
        // A copy asks once, its own question allowing host_transfer with the folder or for the one copy.
        var needed = operation.scopes
        if case .copy = operation.question {
            needed.remove(.hostTransfer)
        }
        var shares: [SharedFolder] = []
        if operation.reachesGuest, let facts, !facts.shares.isEmpty {
            if !facts.shares.allSatisfy({ allows($0, held) }) {
                needed.insert(.hostTransfer)
                shares = facts.shares
            }
        }
        let missing = needed.subtracting(held.scopes)
        guard !missing.isEmpty || !shares.isEmpty else { return nil }
        let profile = try profile(of: session)
        guard missing.isSubset(of: profile.scopes) else {
            throw ServiceError.notPermitted(
                PermissionDenial(operation: Self.describe(operation, facts), reason: .profile(profile)))
        }
        return .grant(
            GrantQuestion(
                target: target, machineName: facts?.name, needed: missing.union(shares.isEmpty ? [] : [.hostTransfer]),
                offered: profile.scopes, shares: shares, administrator: facts?.administrator))
    }

    // These ask each time unless an allowed folder covers them (ADR-0077 point 6).
    private func perOperation(_ subject: ApprovalSubject, of session: AgentSession) async throws -> ApprovalSubject? {
        var subject = subject
        if case .copy(var copy) = subject {
            let held = try await heldScopes(of: session, on: .machine(copy.machine), facts: nil)
            let resolved = try resolve(copy.hostPath)
            if allows(copy, at: resolved, held) {
                return nil
            }
            copy.folder = folder(for: resolved)
            subject = .copy(copy)
        }
        let key = OneTime(session: session.id, subject: subject)
        if oneTime.contains(key) {
            oneTime.remove(key)
            return nil
        }
        return subject
    }

    private func resolve(_ path: String) throws -> ResolvedHostPath {
        do {
            return try files.resolve(path)
        } catch {
            throw ServiceError.invalidInput("\(path) on this Mac cannot be used: \(error)")
        }
    }

    // The folder an allowance would name: the folder a copy writes into, or the one its source is in.
    private func folder(for path: ResolvedHostPath) -> String {
        if !path.missing.isEmpty || (try? files.item(at: path.existing))?.kind == .folder {
            return path.existing
        }
        return (path.existing as NSString).deletingLastPathComponent
    }

    private func covers(_ folders: [FolderAllowance], _ path: String, writing: Bool) -> Bool {
        folders.contains { (!writing || !$0.readOnly) && files.contains($0.path, path) }
    }

    private func allows(_ copy: CopyQuestion, at path: ResolvedHostPath, _ held: Held) -> Bool {
        held.scopes.contains(.hostTransfer) && covers(held.folders, path.existing, writing: copy.direction == .toMac)
    }

    private func allows(_ share: SharedFolder, _ held: Held) -> Bool {
        held.scopes.contains(.hostTransfer)
            && covers(held.folders, share.folder.path(percentEncoded: false), writing: !share.readOnly)
    }

    // MARK: - What a client holds

    private struct Held {
        var scopes: Set<AgentScope> = []
        var folders: [FolderAllowance] = []
        var until: Date?
        var isCreator = false
    }

    private func grants(of client: String, session: AgentSessionID?) throws -> [PermissionGrant] {
        try book().grants.filter { $0.clientKey == client }
            + sessionGrants.filter { $0.clientKey == client && (session == nil || $0.session == session) }
    }

    private func waitsForConfirmation(client: String, machine: VirtualMachineID) throws -> Bool {
        try grants(of: client, session: nil).contains { $0.target == .machine(machine) && $0.needsConfirmation }
    }

    // Explicit grants of the client and this session, and what making the machine gives it (ADR-0077 point 4).
    private func heldScopes(
        of session: AgentSession, on target: PermissionTarget, facts: MachineFacts?
    ) async throws -> Held {
        try await held(client: session.client.key, session: session.id, on: target, facts: facts, depth: 0)
    }

    // `session` nil counts the grants of every session of the client.
    private func held(
        client: String, session: AgentSessionID?, on target: PermissionTarget, facts: MachineFacts?, depth: Int
    ) async throws -> Held {
        let at = now()
        var held = Held()
        for grant in try grants(of: client, session: session) where grant.target == target {
            let scopes = grant.scopes(at: at)
            guard !scopes.isEmpty else { continue }
            held.scopes.formUnion(scopes)
            held.folders += grant.folders
            if let end = grant.expiresAt {
                held.until = min(held.until ?? end, end)
            }
        }
        guard case .machine(let id) = target, depth < 8 else { return held }
        var facts = facts
        if facts == nil {
            facts = await self.facts(of: id)
        }
        guard let facts else { return held }
        // A clone the person made for a trajectory run lends every client its access to the source (ADR-0203).
        if facts.sharesOriginAccess, facts.creator != client, let origin = facts.origin {
            let source = try await self.held(
                client: client, session: session, on: .machine(origin), facts: nil, depth: depth + 1)
            held.scopes.formUnion(source.scopes)
            held.folders += source.folders
            if let end = source.until {
                held.until = min(held.until ?? end, end)
            }
        }
        guard let implied = try await implied(client: client, session: session, on: facts, depth: depth)
        else { return held }
        held.isCreator = true
        held.scopes.formUnion(implied.scopes)
        held.folders += implied.folders
        return held
    }

    // What making a machine gives its creator: on a clone what it holds on the origin, on an original every scope but
    // copies with the Mac and the network while it may create machines. Nil for another client.
    private func implied(client: String, session: AgentSessionID?, on facts: MachineFacts, depth: Int) async throws
        -> (scopes: Set<AgentScope>, folders: [FolderAllowance])?
    {
        guard facts.creator == client else { return nil }
        if let origin = facts.origin {
            let source = try await held(
                client: client, session: session, on: .machine(origin), facts: nil, depth: depth + 1)
            return (source.scopes, source.folders)
        }
        let creates = try await held(client: client, session: session, on: .newMachines, facts: nil, depth: depth + 1)
        guard creates.scopes.contains(.lifecycle) else { return ([], []) }
        return (Set(AgentScope.allCases).subtracting([.hostTransfer, .network, .usb]), [])
    }

    private func facts(of id: VirtualMachineID) async -> MachineFacts? {
        await library.machine(id: id).map { MachineFacts($0) }
    }

    // Grants that give scopes now and what making the machine gave its creator (ADR-0243).
    public func agents(reaching machine: MachineFacts) async -> [MachineReach.Agent] {
        let at = now()
        var held: [String: Set<AgentScope>] = [:]
        for grant in ((try? book().grants) ?? []) + sessionGrants where grant.target == .machine(machine.id) {
            held[grant.clientKey, default: []].formUnion(grant.scopes(at: at))
        }
        if let creator = machine.creator,
            let implied = try? await implied(client: creator, session: nil, on: machine, depth: 0)
        {
            held[creator, default: []].formUnion(implied.scopes)
        }
        let known = (try? knownClients()) ?? []
        return held.filter { !$0.value.isEmpty }
            .map { key, scopes in
                let name = known.first { $0.client.key == key }?.client.displayName ?? key
                return MachineReach.Agent(client: name, scopes: Array(scopes))
            }
            .sorted { $0.client.localizedStandardCompare($1.client) == .orderedAscending }
    }

    // What the session's client may do with each of the machines.
    public func machineAccess(for session: AgentSession, on machines: [MachineFacts]) async throws -> [MachineAccess] {
        var access: [MachineAccess] = []
        for machine in machines {
            let held = try await heldScopes(of: session, on: .machine(machine.id), facts: machine)
            access.append(
                MachineAccess(
                    machine: machine.id, scopes: held.scopes, folders: held.folders, until: held.until,
                    needsConfirmation: try waitsForConfirmation(client: session.client.key, machine: machine.id),
                    isCreator: held.isCreator))
        }
        return access
    }

    // Whether the session's client has the scope on the target now, without asking anyone; a session that ended has
    // nothing.
    public func holds(_ scope: AgentScope, on target: PermissionTarget, for session: AgentSession) async -> Bool {
        guard sessions[session.id] != nil else { return false }
        if case .machine(let id) = target, (try? waitsForConfirmation(client: session.client.key, machine: id)) == true
        {
            return false
        }
        return (try? await heldScopes(of: session, on: target, facts: nil).scopes.contains(scope)) ?? false
    }

    // MARK: - Questions

    // One open grant question per session and target, which scopes and shares needed meanwhile join; any other
    // subject is asked once while it is open.
    private func ask(_ subject: ApprovalSubject, for session: AgentSession) async throws -> ApprovalTicket {
        expireQuestions()
        let at = now()
        if let open = questions.values.first(where: { $0.session == session.id && Self.same($0.subject, subject) }
        ) {
            switch open.state {
            case .pending:
                if case .grant(var current) = open.subject, case .grant(let added) = subject {
                    current.needed.formUnion(added.needed)
                    if current.shares.isEmpty {
                        current.shares = added.shares
                    }
                    if open.subject != .grant(current) {
                        questions[open.id]?.subject = .grant(current)
                        // The app's poll sends it again, so that the sheet shows what joined.
                        lastSequence += 1
                        questions[open.id]?.sequence = lastSequence
                    }
                }
                return questions[open.id]?.ticket ?? open.ticket
            case .expired:
                questions[open.id] = nil
                throw ServiceError.approvalExpired(open.subject.summary)
            case .allowed, .denied:
                questions[open.id] = nil
            }
        }
        lastSequence += 1
        let question = ApprovalRequest(
            sequence: lastSequence, client: session.client, session: session.id, transport: session.transport,
            subject: subject, createdAt: at)
        questions[question.id] = question
        if !isAppWaiting {
            await presenter.openApp()
        }
        return question.ticket
    }

    // Grant questions are the same for a target whatever scopes they hold; others by what they ask.
    private static func same(_ lhs: ApprovalSubject, _ rhs: ApprovalSubject) -> Bool {
        switch (lhs, rhs) {
        case (.grant(let left), .grant(let right)): left.target == right.target
        default: lhs == rhs
        }
    }

    private var isAppWaiting: Bool {
        lastAppPoll.map { ContinuousClock.now - $0 < timing.appWaiting } ?? false
    }

    // Answered questions stay a while for the sessions that wait for them.
    private func expireQuestions() {
        let at = now()
        for (id, question) in questions where question.hasExpired(at: at) {
            answered(id, .expired)
        }
        questions = questions.filter {
            !$0.value.state.isFinal || at < $0.value.expiresAt.addingTimeInterval(ApprovalRequest.lifetime)
        }
    }

    // The app's long poll: questions after `sequence`, open or answered since.
    public func approvals(after sequence: UInt64?, waiting wait: Duration) async throws -> [ApprovalRequest] {
        guard wait >= .zero, wait <= .seconds(30) else {
            throw ServiceError.invalidInput("A wait for questions lasts at most 30 seconds.")
        }
        let deadline = ContinuousClock.now + wait
        while true {
            lastAppPoll = .now
            expireQuestions()
            let found = questions.values.filter { $0.sequence > (sequence ?? 0) }.sorted { $0.sequence < $1.sequence }
            if !found.isEmpty || ContinuousClock.now >= deadline {
                return found
            }
            try await Task.sleep(for: timing.poll)
        }
    }

    // An answer moves a question past the poll's sequence so that every app sees it end.
    private func answered(_ id: ApprovalID, _ state: ApprovalState) {
        lastSequence += 1
        questions[id]?.state = state
        questions[id]?.sequence = lastSequence
    }

    // Only the sheet answers. A refusal holds the client and target for 10 minutes without a new question.
    public func answer(_ id: ApprovalID, with answer: ApprovalAnswer) throws {
        expireQuestions()
        guard let question = questions[id] else { throw ServiceError.invalidInput("There is no question \(id).") }
        guard question.state == .pending else {
            throw ServiceError.invalidInput("Question \(id) is \(question.state.rawValue) already.")
        }
        let at = now()
        switch answer {
        case .deny:
            let target = question.subject.target
            refusals[Refusal(client: question.client.key, target: target)] =
                (at.addingTimeInterval(ApprovalRequest.refusalHold), nil)
            // The refusal holds them all, so none is left to allow.
            for (other, open) in questions
            where open.state == .pending && open.client.key == question.client.key && open.subject.target == target {
                answered(other, .denied)
            }
        case .allow(let duration, let scopes, let folder, let shown):
            // Scopes joined after the sheet showed it would count as refused without the person seeing them.
            if let shown, shown != question.sequence {
                throw ServiceError.invalidInput(
                    "Question \(id) changed after it was shown: it now asks to \(question.subject.summary).")
            }
            do {
                try allow(question, duration: duration, scopes: scopes, folder: folder, at: at)
            } catch let error as AgentAccessError {
                throw ServiceError.invalidInput(error.description)
            }
            answered(id, .allowed)
        }
    }

    private func allow(
        _ question: ApprovalRequest, duration: GrantDuration?, scopes: Set<AgentScope>, folder: String?, at: Date
    ) throws {
        let client = question.client
        switch question.subject {
        case .grant(let asked):
            let chosen = scopes.intersection(asked.offered)
            guard !chosen.isEmpty else {
                throw ServiceError.invalidInput("Tick a scope to allow, or choose Don't Allow.")
            }
            // The scopes the person left out count as refused.
            let left = asked.needed.subtracting(chosen)
            if !left.isEmpty {
                refusals[Refusal(client: client.key, target: asked.target)] =
                    (at.addingTimeInterval(ApprovalRequest.refusalHold), left)
            }
            let folders = chosen.contains(.hostTransfer) ? asked.shares.map(FolderAllowance.init) : []
            try add(
                PermissionGrant.granting(
                    chosen, folders: folders, to: client, on: asked.target, for: duration ?? .session,
                    session: question.session, at: at))
        case .copy(let copy):
            guard let folder else {
                oneTime.insert(OneTime(session: question.session, subject: question.subject))
                return
            }
            try add(
                PermissionGrant.granting(
                    [.hostTransfer], folders: [FolderAllowance(path: folder, readOnly: copy.direction == .toGuest)],
                    to: client, on: .machine(copy.machine), for: duration ?? .session, session: question.session,
                    at: at))
        case .hostFile, .deleteMachine, .forward, .egress:
            oneTime.insert(OneTime(session: question.session, subject: question.subject))
        case .useAgain(let machine, _):
            try confirm(client.key, on: machine)
        }
    }

    private func add(_ grant: PermissionGrant) throws {
        if grant.session != nil {
            sessionGrants.append(grant)
        } else {
            try change { $0.grants.append(grant) }
        }
    }

    private func confirm(_ client: String, on machine: VirtualMachineID) throws {
        let flagged = { (grant: PermissionGrant) in grant.clientKey == client && grant.target == .machine(machine) }
        for index in sessionGrants.indices where flagged(sessionGrants[index]) {
            sessionGrants[index].needsConfirmation = false
        }
        try change { book in
            for index in book.grants.indices where flagged(book.grants[index]) {
                book.grants[index].needsConfirmation = false
            }
            book.grants.removeAll { flagged($0) && $0.scopes.isEmpty }
        }
    }

    // The asking session waits for the person's answer, at most `wait`.
    public func waitForApproval(_ id: ApprovalID, for session: AgentSession, waiting wait: Duration) async throws
        -> ApprovalOutcome
    {
        guard let first = questions[id] else { throw ServiceError.invalidInput("There is no question \(id).") }
        guard first.session == session.id else {
            throw ServiceError.invalidInput("Question \(id) is another session's.")
        }
        let deadline = ContinuousClock.now + min(wait, .seconds(30))
        while true {
            expireQuestions()
            guard let question = questions[id] else { return .expired }
            switch question.state {
            case .allowed: return .allowed
            case .denied: return .denied
            case .expired: return .expired
            case .pending where ContinuousClock.now >= deadline: return .pending(question.ticket)
            case .pending: try await Task.sleep(for: timing.poll)
            }
        }
    }

    // MARK: - The person's view and changes

    // `machines` are the library's, whose creators' access it says.
    public func permissions(machines: [MachineFacts] = []) async throws -> AgentPermissions {
        expireQuestions()
        var creators: [CreatorAccess] = []
        for machine in machines {
            guard let creator = machine.creator,
                let implied = try await implied(client: creator, session: nil, on: machine, depth: 0)
            else { continue }
            creators.append(
                CreatorAccess(machine: machine.id, client: creator, scopes: implied.scopes, origin: machine.origin))
        }
        return AgentPermissions(
            clients: try knownClients(), grants: try book().grants + sessionGrants,
            questions: questions.values.filter { $0.state == .pending }.sorted { $0.sequence < $1.sequence },
            creatorAccess: creators)
    }

    // The clients seen, and the unidentified programs of running sessions, which are never kept.
    private func knownClients() throws -> [KnownClient] {
        var known = try book().clients
        for session in sessions.values.sorted(by: { $0.startedAt < $1.startedAt })
        where session.client.kind == .unidentified && !known.contains(where: { $0.client.key == session.client.key }) {
            known.append(KnownClient(client: session.client, firstSeen: session.startedAt, lastSeen: session.startedAt))
        }
        return known
    }

    // The one client a grant names: by its key, by a name only one client has, or as the program at a path now, whose
    // signature osmatesd reads before the client's first call.
    private func client(_ reference: String) throws -> AgentClient {
        let known = try knownClients()
        if let found = known.first(where: { $0.client.key == reference }) { return found.client }
        if reference.hasPrefix("/") {
            let client = AgentClient(signature: try signature(ofExecutable: reference))
            try change { $0.saw(client, at: now()) }
            return client
        }
        let named = known.filter { $0.client.name == reference || $0.client.displayName == reference }
        guard named.count < 2 else {
            let keys = named.map { "\($0.client.key) (last seen \($0.lastSeen.formatted(.iso8601)))" }
            throw ServiceError.invalidInput(
                "\(named.count) clients are called \(reference): \(keys.joined(separator: ", ")). Name one by its key "
                    + "or by the path of its executable.")
        }
        guard let found = named.first else { throw Self.unknown(reference) }
        return found.client
    }

    // Every client a revocation names: by its key, every client with the name, or the program at a path now with every
    // build seen there before, as an ad hoc program gets a new key with each.
    private func clients(_ reference: String) throws -> [AgentClient] {
        let known = try knownClients().map(\.client)
        if let found = known.first(where: { $0.key == reference }) { return [found] }
        guard reference.hasPrefix("/") else {
            let named = known.filter { $0.name == reference || $0.displayName == reference }
            guard !named.isEmpty else { throw Self.unknown(reference) }
            return named
        }
        let earlier = known.filter { $0.executable == reference }
        do {
            let current = AgentClient(signature: try signature(ofExecutable: reference))
            return [current] + earlier.filter { $0.key != current.key }
        } catch  where !earlier.isEmpty {
            return earlier
        }
    }

    private func signature(ofExecutable path: String) throws -> CodeSignature {
        do {
            return try identities.signature(ofExecutable: path)
        } catch {
            throw ServiceError.invalidInput("\(path) cannot be read as a program: \(error)")
        }
    }

    private static func unknown(_ reference: String) -> ServiceError {
        .invalidInput("OSMates has not seen a client called \(reference). Name it by the path of its executable.")
    }

    // Whether the person lets programs in the machine ask for its snapshots, reverts and restarts (ADR-0131).
    public func guestAllowed(on machine: VirtualMachineID) -> Bool {
        let key = AgentClient.guestKeyPrefix + machine.description
        let at = now()
        return ((try? book().grants) ?? []).contains {
            $0.clientKey == key && $0.target == .machine(machine) && $0.scopes(at: at).contains(.snapshots)
        }
    }

    // `target` is the request's, which the caller found; `guest` names the programs in that machine, and `name` is the
    // machine's, which the guest client is called after.
    public func grant(_ request: GrantRequest, on target: PermissionTarget, named name: String? = nil) async throws
        -> PermissionGrant
    {
        let client: AgentClient
        if request.client == GuestClient.name {
            guard case .machine(let machine) = target else {
                throw ServiceError.invalidInput("Programs in a machine are allowed on that machine; name the machine.")
            }
            client = AgentClient.guest(of: machine, named: name ?? machine.description)
            try change { $0.saw(client, at: now()) }
        } else {
            client = try self.client(request.client)
        }
        guard request.duration != .session else {
            throw ServiceError.invalidInput("A grant from the person lasts 24 hours or always.")
        }
        guard !request.scopes.isEmpty else { throw ServiceError.invalidInput("Name at least one scope.") }
        if target == .newMachines, request.scopes != [.lifecycle] {
            throw ServiceError.invalidInput("On new machines only lifecycle can be granted.")
        }
        let at = now()
        let grant: PermissionGrant
        do {
            grant = try PermissionGrant.granting(
                request.scopes, folders: request.folders, to: client, on: target, for: request.duration, at: at)
        } catch let error as AgentAccessError {
            throw ServiceError.invalidInput(error.description)
        }
        if request.replacing {
            // The book changes once, markers of End Session too; session grants go only once it is written.
            try change { book in
                book.grants.removeAll { $0.clientKey == client.key && $0.target == target }
                book.grants.append(grant)
            }
            sessionGrants.removeAll { $0.clientKey == client.key && $0.target == target }
        } else {
            try add(grant)
        }
        refusals = refusals.filter { $0.key.client != client.key || $0.key.target != target }
        // A replacing grant took the place of the client's markers there too.
        if case .machine(let machine) = target, !request.replacing {
            try confirm(client.key, on: machine)
        }
        await settle(client.key)
        return grant
    }

    // The person's bound on every session of a client, from its next call; the client as `grant` names it (ADR-0143).
    public func setClientProfile(_ request: ClientProfileRequest) throws {
        guard request.client != GuestClient.name else {
            throw ServiceError.invalidInput("Programs in a machine have no profile; they may only ask for snapshots.")
        }
        let client = try self.client(request.client)
        guard client.kind != .unidentified, client.kind != .guest else {
            throw ServiceError.invalidInput(
                "\(client.displayName) is known by its session only, which ends with it, so it keeps no profile.")
        }
        try change { $0.setProfile(request.profile, of: client, at: now()) }
    }

    // A client waits for the answer before it calls again, so allow answers what the next try would pass.
    private func settle(_ client: String) async {
        expireQuestions()
        let open = questions.values.filter { $0.client.key == client && $0.state == .pending }
        for question in open.sorted(by: { $0.sequence < $1.sequence }) {
            guard let session = sessions[question.session], await isAllowed(question.subject, for: session),
                // A join or an answer while it waited moves the sequence.
                questions[question.id]?.sequence == question.sequence
            else { continue }
            answered(question.id, .allowed)
        }
    }

    private func isAllowed(_ subject: ApprovalSubject, for session: AgentSession) async -> Bool {
        // The next try asks to use the machine again first.
        if case .machine(let machine) = subject.target,
            (try? waitsForConfirmation(client: session.client.key, machine: machine)) != false
        {
            return false
        }
        switch subject {
        case .grant(let asked):
            guard let held = try? await heldScopes(of: session, on: asked.target, facts: nil) else { return false }
            return asked.needed.isSubset(of: held.scopes) && asked.shares.allSatisfy { allows($0, held) }
        case .copy(let copy):
            guard let held = try? await heldScopes(of: session, on: .machine(copy.machine), facts: nil),
                let resolved = try? resolve(copy.hostPath)
            else { return false }
            return allows(copy, at: resolved, held)
        case .useAgain:
            return true
        case .hostFile, .deleteMachine, .forward, .egress:
            return false
        }
    }

    // `target` nil revokes on every machine; `guest` the programs in the target machine, or in every one.
    public func revoke(_ request: RevokeRequest, on target: PermissionTarget?) throws -> Int {
        let keys: Set<String>
        if request.client == GuestClient.name {
            switch target {
            case .machine(let machine): keys = [AgentClient.guestKeyPrefix + machine.description]
            case nil: keys = Set(try book().grants.map(\.clientKey).filter { $0.hasPrefix(AgentClient.guestKeyPrefix) })
            case .newMachines:
                throw ServiceError.invalidInput("Programs in a machine are allowed on that machine only.")
            }
        } else {
            keys = Set(try clients(request.client).map(\.key))
        }
        let matches = { (grant: PermissionGrant) in
            keys.contains(grant.clientKey) && (target.map { grant.target == $0 } ?? true)
        }
        let revoke = { (grant: inout PermissionGrant) -> Bool in
            guard matches(grant) else { return false }
            if request.scopes.isEmpty {
                grant.scopes = []
            } else {
                guard !grant.scopes.isDisjoint(with: request.scopes) else { return false }
                grant.scopes.subtract(request.scopes)
            }
            // Folders are what copies may reach, so they go with copies, and copies allowed later reach only theirs.
            if !grant.scopes.contains(.hostTransfer) {
                grant.folders = []
            }
            return true
        }
        var count = 0
        for index in sessionGrants.indices where revoke(&sessionGrants[index]) {
            count += 1
        }
        sessionGrants.removeAll { $0.scopes.isEmpty }
        try change { book in
            for index in book.grants.indices where revoke(&book.grants[index]) {
                count += 1
            }
            book.grants.removeAll { $0.scopes.isEmpty && !$0.needsConfirmation }
        }
        return count
    }

    // A deleted machine takes its grants and questions with it.
    public func machineDeleted(_ id: VirtualMachineID) throws {
        sessionGrants.removeAll { $0.target == .machine(id) }
        for (key, question) in questions where question.subject.target == .machine(id) && question.state == .pending {
            answered(key, .expired)
        }
        try change { $0.grants.removeAll { $0.target == .machine(id) } }
    }

    // End Session and Undo: the holder's grants for this session go, and every client asks the person again before it
    // uses the machine, the creator too (ADR-0077 point 9).
    public func sessionEnded(on machine: VirtualMachineID, holder: AgentSessionID?, creator: String?) throws {
        sessionGrants.removeAll { $0.session == holder && $0.target == .machine(machine) }
        for index in sessionGrants.indices where sessionGrants[index].target == .machine(machine) {
            sessionGrants[index].needsConfirmation = true
        }
        try change { book in
            for index in book.grants.indices where book.grants[index].target == .machine(machine) {
                book.grants[index].needsConfirmation = true
            }
            if let creator, !book.grants.contains(where: { $0.clientKey == creator && $0.target == .machine(machine) })
            {
                book.grants.append(
                    PermissionGrant(clientKey: creator, target: .machine(machine), scopes: [], needsConfirmation: true))
            }
        }
    }

    private static func describe(_ operation: AgentOperation, _ facts: MachineFacts?) -> String {
        let what =
            switch operation.kind {
            case .observe: "seeing"
            case .readFiles: "reading files of"
            case .input: "typing into"
            case .execute: "running programs in"
            case .writeFiles: "writing files in"
            case .snapshot: "taking snapshots of"
            case .revert: "reverting"
            case .start: "starting"
            case .stop: "stopping"
            case .copy: "copying files between this Mac and"
            case .control: "taking the lease of"
            case .cancel: "cancelling jobs of"
            case .forward: "forwarding this Mac's ports to"
            case .create: "creating machines"
            case .clone: "cloning"
            case .run: "running throwaway clones of"
            case .delete: "deleting"
            case .growDisk: "growing the disk of"
            case .egress: "narrowing the network access of"
            case .usb: "attaching this Mac's USB devices to"
            case .rename: "renaming"
            }
        guard operation.kind != .create else { return what }
        return "\(what) \(facts?.name ?? "machines")"
    }
}

// The person's side of permissions, for the app and the command line: grants by machine name, and the questions only
// the app answers.
public struct PersonAccess: AgentAccessService {
    let access: AgentAccess
    let supervisor: VirtualMachineSupervisor

    public init(_ access: AgentAccess, machines supervisor: VirtualMachineSupervisor) {
        self.access = access
        self.supervisor = supervisor
    }

    public func permissions() async throws -> AgentPermissions {
        let machines = try await supervisor.virtualMachines()
        var facts: [MachineFacts] = []
        for machine in machines {
            if let found = try? await supervisor.facts(of: machine.id) {
                facts.append(found)
            }
        }
        var permissions = try await access.permissions(machines: facts)
        for machine in machines {
            permissions.machineNames[machine.id] = machine.name
        }
        return permissions
    }

    public func grant(_ request: GrantRequest) async throws -> PermissionGrant {
        if request.client == GuestClient.name {
            guard case .machine(let name) = request.target else {
                throw ServiceError.invalidInput("Programs in a machine are allowed on that machine; name the machine.")
            }
            let machine = try await supervisor.libraryMachineForGuest(named: name)
            return try await access.grant(request, on: .machine(machine.id), named: machine.name)
        }
        let target: PermissionTarget =
            switch request.target {
            case .machine(let name): .machine(try await supervisor.facts(of: name).id)
            case .newMachines: .newMachines
            }
        return try await access.grant(request, on: target)
    }

    public func setClientProfile(_ request: ClientProfileRequest) async throws -> AgentPermissions {
        try await access.setClientProfile(request)
        return try await permissions()
    }

    public func revoke(_ request: RevokeRequest) async throws -> Int {
        let target: PermissionTarget? =
            switch request.target {
            case .everything: nil
            case .machine(let name): .machine(try await supervisor.facts(of: name).id)
            case .newMachines: .newMachines
            }
        return try await access.revoke(request, on: target)
    }

    public func approvals(after sequence: UInt64?, waiting wait: Duration) async throws -> [ApprovalRequest] {
        try await access.approvals(after: sequence, waiting: wait)
    }

    public func answer(_ id: ApprovalID, with answer: ApprovalAnswer) async throws {
        try await access.answer(id, with: answer)
    }

    public func waitForApproval(_ id: ApprovalID, waiting wait: Duration) async throws -> ApprovalOutcome {
        throw ServiceError.invalidInput("Only the agent's session that asked waits for a question's answer.")
    }

    public func machineAccess() async throws -> [MachineAccess] {
        throw ServiceError.invalidInput("The person has every machine; access is an agent's session's.")
    }
}
