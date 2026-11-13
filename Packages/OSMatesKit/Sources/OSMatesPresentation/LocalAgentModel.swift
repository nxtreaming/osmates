import Foundation
import OSMatesApplication
import OSMatesDomain
import Observation

// One conversation with the person's own agent over ACP, in the Agent window of the app or of a machine (ADR-0200).
// The agent gets OSMates' MCP server with the profile the person picked, so what it does to machines goes through
// osmatesd's permissions, leases and audit like any agent's.
@MainActor
@Observable
public final class LocalAgentModel {
    public enum Phase: Hashable, Sendable {
        case idle
        case starting
        case ready
        // The agent's process ended by itself.
        case ended(LocalAgentExit)
    }

    public struct Entry: Hashable, Sendable, Identifiable {
        public enum Content: Hashable, Sendable {
            case person(String)
            case agent(String, message: String?)
            case thought(String, message: String?)
            case toolCall(LocalAgentToolCall)
            case plan([LocalAgentPlanEntry])
            // A turn that ended otherwise than by the agent's last answer.
            case stopped(LocalAgentStopReason)
            case failure(LocalAgentFailure)
        }

        public let id: Int
        public var content: Content
    }

    // The machine whose window opened the panel, which each prompt of a session names first.
    public struct Machine: Hashable, Sendable {
        public var id: VirtualMachineID
        public var name: String

        public init(id: VirtualMachineID, name: String) {
            self.id = id
            self.name = name
        }

        public var link: LocalAgentPrompt.Link {
            LocalAgentPrompt.Link(name: name, uri: "osmates://\(name)/info")
        }
    }

    public struct Dependencies: Sendable {
        public var agents: any LocalAgents
        public var finder: any LocalAgentFinder
        // OSMates' MCP server, `osmates mcp` with the profile.
        public var server: @Sendable (AgentProfile) -> LocalAgentServer
        public var preference: LocalAgentPreference

        public init(
            agents: any LocalAgents, finder: any LocalAgentFinder,
            server: @escaping @Sendable (AgentProfile) -> LocalAgentServer, preference: LocalAgentPreference
        ) {
            self.agents = agents
            self.finder = finder
            self.server = server
            self.preference = preference
        }
    }

    public static let maximumEntries = 2_000

    public let machine: Machine?
    public private(set) var phase: Phase = .idle
    public private(set) var programs: [LocalAgentProgram] = []
    public var program: LocalAgentProgram? {
        didSet { if let program { dependencies.preference.program = program } }
    }
    public var profile: AgentProfile {
        didSet { dependencies.preference.profile = profile }
    }
    public var folder: String {
        didSet { dependencies.preference.folder = folder }
    }
    public var draft = ""
    public private(set) var info: LocalAgentInfo?
    public private(set) var session: LocalAgentSessionID?
    public private(set) var title: String?
    public private(set) var entries: [Entry] = []
    public private(set) var sessions: [LocalAgentSessionSummary] = []
    // The agent's questions, the first of which shows.
    public private(set) var permissions: [LocalAgentPermission] = []
    public private(set) var isWorking = false
    // Why the last start, session change or turn failed.
    public private(set) var failure: LocalAgentFailure?

    @ObservationIgnored private let dependencies: Dependencies
    @ObservationIgnored private var connection: (any LocalAgentConnection)?
    @ObservationIgnored private var following: Task<Void, Never>?
    @ObservationIgnored private var nextEntry = 0
    @ObservationIgnored private var namedMachine = false

    public init(machine: Machine? = nil, dependencies: Dependencies, home: String = NSHomeDirectory()) {
        self.machine = machine
        self.dependencies = dependencies
        profile = dependencies.preference.profile ?? .full
        folder = dependencies.preference.folder ?? home
        program = dependencies.preference.program
    }

    public var isConnected: Bool {
        connection != nil
    }

    public var canStart: Bool {
        program != nil && connection == nil && phase != .starting
    }

    public var canSend: Bool {
        connection != nil && session != nil && !isWorking
            && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var canReopen: Bool {
        connection != nil && !isWorking && info?.canReopenSessions == true
    }

    public var permission: LocalAgentPermission? {
        permissions.first
    }

    // The agents found on this Mac, and the program the person chose before when it is not one of them.
    public func findPrograms() async {
        let finder = dependencies.finder
        var found = await Task.detached { finder.installed() }.value
        for other in dependencies.preference.others where !found.contains(other) {
            found.append(other)
        }
        programs = found
        if program == nil || program.map({ !programs.contains($0) }) == true {
            program = programs.first
        }
    }

    // A program the person chose by its file, kept for the next time.
    public func choose(executable: String, arguments: [String] = []) {
        let name = URL(filePath: executable).lastPathComponent
        let chosen = LocalAgentProgram(name: name, executable: executable, arguments: arguments)
        if !programs.contains(chosen) {
            programs.append(chosen)
            dependencies.preference.others = Array((dependencies.preference.others + [chosen]).suffix(5))
        }
        program = chosen
    }

    public func start() async {
        guard canStart, let program else { return }
        phase = .starting
        failure = nil
        entries = []
        do {
            let connection = try await dependencies.agents.connect(program, in: folder)
            self.connection = connection
            info = connection.info
            follow(connection)
            try await openNewSession(on: connection)
            phase = .ready
            await refreshSessions()
        } catch {
            failure = Self.failure(error)
            await end(keepingFailure: true)
        }
    }

    public func newSession() async {
        guard let connection, !isWorking else { return }
        failure = nil
        do {
            try await openNewSession(on: connection)
        } catch {
            failure = Self.failure(error)
        }
    }

    public func send() async {
        guard canSend, let connection, let session else { return }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        draft = ""
        failure = nil
        append(.person(text))
        var prompt = LocalAgentPrompt(text: text)
        if let machine, !namedMachine {
            prompt.links = [machine.link]
            namedMachine = true
        }
        isWorking = true
        defer { isWorking = false }
        do {
            let reason = try await connection.prompt(prompt, in: session)
            if reason == .cancelled {
                cancelUnfinishedCalls()
            }
            if reason != .endTurn {
                append(.stopped(reason))
            }
        } catch {
            cancelUnfinishedCalls()
            append(.failure(Self.failure(error)))
        }
    }

    // Stop: the turn ends, and the agent's open questions are answered `cancelled`
    // (https://agentclientprotocol.com/protocol/v1/prompt-turn.md#cancellation).
    public func stop() async {
        guard isWorking, let connection, let session else { return }
        cancelUnfinishedCalls()
        permissions.removeAll { $0.session == session }
        await connection.cancel(session)
    }

    // An option of the agent's question, or nil to refuse as Escape does.
    public func answer(_ permission: LocalAgentPermission, with option: LocalAgentPermission.Option?) async {
        permissions.removeAll { $0.id == permission.id }
        guard let connection else { return }
        await connection.answer(permission.id, with: (option ?? permission.refusal)?.id)
    }

    public func refreshSessions() async {
        guard let connection, connection.info.canReopenSessions else {
            sessions = []
            return
        }
        do {
            sessions = try await connection.sessions(in: folder).sorted {
                ($0.updated ?? .distantPast) > ($1.updated ?? .distantPast)
            }
        } catch {
            sessions = []
        }
    }

    // A past session: loaded with its conversation where the agent replays it, else resumed without it.
    public func reopen(_ summary: LocalAgentSessionSummary) async {
        guard canReopen, let connection, let info else { return }
        failure = nil
        entries = []
        session = summary.id
        title = summary.title
        namedMachine = false
        let servers = [dependencies.server(profile)]
        do {
            if info.canLoadSessions {
                try await connection.load(summary.id, in: summary.folder, servers: servers)
            } else {
                try await connection.resume(summary.id, in: summary.folder, servers: servers)
            }
        } catch {
            session = nil
            failure = Self.failure(error)
        }
    }

    // When the window closes, or before another agent starts.
    public func end() async {
        await end(keepingFailure: false)
    }

    private func end(keepingFailure: Bool) async {
        let connection = connection
        self.connection = nil
        session = nil
        permissions = []
        isWorking = false
        if !keepingFailure {
            failure = nil
        }
        await connection?.close()
        following?.cancel()
        following = nil
        phase = .idle
    }

    private func openNewSession(on connection: any LocalAgentConnection) async throws {
        let session = try await connection.newSession(in: folder, servers: [dependencies.server(profile)])
        self.session = session
        title = nil
        entries = []
        namedMachine = false
    }

    private func follow(_ connection: any LocalAgentConnection) {
        following?.cancel()
        let events = connection.events
        following = Task { [weak self] in
            for await event in events {
                guard let self else { return }
                self.take(event, from: connection)
            }
        }
    }

    private func take(_ event: LocalAgentEvent, from source: any LocalAgentConnection) {
        guard source === connection else { return }
        switch event {
        case .update(let session, let update):
            guard session == self.session else { return }
            apply(update)
        case .permission(let permission):
            guard permission.session == session else {
                Task { await source.answer(permission.id, with: nil) }
                return
            }
            permissions.append(permission)
        case .permissionWithdrawn(let id):
            permissions.removeAll { $0.id == id }
        case .exited(let exit):
            connection = nil
            session = nil
            permissions = []
            cancelUnfinishedCalls()
            phase = .ended(exit)
        }
    }

    func apply(_ update: LocalAgentUpdate) {
        switch update {
        case .userText(let text, let message):
            if case .person(let before) = entries.last?.content, message == nil {
                entries[entries.count - 1].content = .person(before + text)
            } else {
                append(.person(text))
            }
        case .agentText(let text, let message):
            if case .agent(let before, let last) = entries.last?.content, last == message {
                entries[entries.count - 1].content = .agent(before + text, message: message)
            } else {
                append(.agent(text, message: message))
            }
        case .thought(let text, let message):
            if case .thought(let before, let last) = entries.last?.content, last == message {
                entries[entries.count - 1].content = .thought(before + text, message: message)
            } else {
                append(.thought(text, message: message))
            }
        case .toolCall(let call):
            if let index = index(ofCall: call.id) {
                entries[index].content = .toolCall(call)
            } else {
                append(.toolCall(call))
            }
        case .toolCallUpdate(let change):
            if let index = index(ofCall: change.id), case .toolCall(var call) = entries[index].content {
                call.apply(change)
                entries[index].content = .toolCall(call)
            } else {
                append(.toolCall(LocalAgentToolCall(change)))
            }
        case .plan(let plan):
            if let index = entries.lastIndex(where: { if case .plan = $0.content { true } else { false } }) {
                entries[index].content = .plan(plan)
            } else {
                append(.plan(plan))
            }
        case .title(let title):
            self.title = title
        }
    }

    private func index(ofCall id: String) -> Int? {
        entries.lastIndex { entry in
            if case .toolCall(let call) = entry.content { call.id == id } else { false }
        }
    }

    private func append(_ content: Entry.Content) {
        entries.append(Entry(id: nextEntry, content: content))
        nextEntry += 1
        if entries.count > Self.maximumEntries {
            entries.removeFirst(entries.count - Self.maximumEntries)
        }
    }

    private func cancelUnfinishedCalls() {
        for index in entries.indices {
            if case .toolCall(var call) = entries[index].content, !call.status.isFinished {
                call.status = .cancelled
                entries[index].content = .toolCall(call)
            }
        }
    }

    private static func failure(_ error: any Error) -> LocalAgentFailure {
        if let failure = error as? LocalAgentFailure { return failure }
        return .refused(String(describing: error))
    }
}

// What the panel remembers between windows, in the app's defaults.
public struct LocalAgentPreference: Sendable {
    static let programKey = "LocalAgentProgram"
    static let othersKey = "LocalAgentOthers"
    static let profileKey = "LocalAgentProfile"
    static let folderKey = "LocalAgentFolder"

    // nil is the app's own defaults.
    private let suite: String?

    public init(suite: String?) {
        self.suite = suite
    }

    private var defaults: UserDefaults? {
        UserDefaults(suiteName: suite)
    }

    public var program: LocalAgentProgram? {
        get {
            defaults?.data(forKey: Self.programKey).flatMap {
                try? JSONDecoder().decode(LocalAgentProgram.self, from: $0)
            }
        }
        nonmutating set { defaults?.set(newValue.flatMap { try? JSONEncoder().encode($0) }, forKey: Self.programKey) }
    }

    public var others: [LocalAgentProgram] {
        get {
            defaults?.data(forKey: Self.othersKey).flatMap {
                try? JSONDecoder().decode([LocalAgentProgram].self, from: $0)
            }
                ?? []
        }
        nonmutating set { defaults?.set(try? JSONEncoder().encode(newValue), forKey: Self.othersKey) }
    }

    public var profile: AgentProfile? {
        get { defaults?.string(forKey: Self.profileKey).flatMap(AgentProfile.init(rawValue:)) }
        nonmutating set { defaults?.set(newValue?.rawValue, forKey: Self.profileKey) }
    }

    public var folder: String? {
        get { defaults?.string(forKey: Self.folderKey) }
        nonmutating set { defaults?.set(newValue, forKey: Self.folderKey) }
    }
}
