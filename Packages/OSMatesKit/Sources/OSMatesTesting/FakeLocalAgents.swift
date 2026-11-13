import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// Agents found and connected in memory, for the panel's model (ADR-0200); FakeACPAgent is the wire-level fake.
public final class FakeLocalAgents: LocalAgents, LocalAgentFinder, Sendable {
    private struct State {
        var found: [LocalAgentProgram]
        var info: LocalAgentInfo
        var failure: LocalAgentFailure?
        var sessionFailure: LocalAgentFailure?
        var connections: [FakeLocalAgentConnection] = []
        var connected: [(LocalAgentProgram, String)] = []
    }

    private let state: Mutex<State>

    public init(found: [LocalAgentProgram] = [], info: LocalAgentInfo = LocalAgentInfo(name: "Fake Agent")) {
        state = Mutex(State(found: found, info: info))
    }

    public var connection: FakeLocalAgentConnection? { state.withLock { $0.connections.last } }
    public var connectedFolders: [String] { state.withLock { $0.connected.map(\.1) } }

    public func failConnecting(with failure: LocalAgentFailure?) {
        state.withLock { $0.failure = failure }
    }

    // `session/new` of each connection from now on fails so.
    public func failNewSessions(with failure: LocalAgentFailure?) {
        state.withLock { $0.sessionFailure = failure }
    }

    public func installed() -> [LocalAgentProgram] {
        state.withLock { $0.found }
    }

    public func connect(_ program: LocalAgentProgram, in folder: String) async throws -> any LocalAgentConnection {
        try state.withLock { state in
            state.connected.append((program, folder))
            if let failure = state.failure { throw failure }
            let connection = FakeLocalAgentConnection(info: state.info)
            connection.failNewSession(with: state.sessionFailure)
            state.connections.append(connection)
            return connection
        }
    }
}

public final class FakeLocalAgentConnection: LocalAgentConnection, Sendable {
    public struct Prompt: Sendable {
        public var prompt: LocalAgentPrompt
        public var session: LocalAgentSessionID
    }

    private struct State {
        var sessions = 0
        var listed: [LocalAgentSessionSummary] = []
        var newSessionFailure: LocalAgentFailure?
        var servers: [[LocalAgentServer]] = []
        var prompts: [Prompt] = []
        var turn: CheckedContinuation<LocalAgentStopReason, any Error>?
        var cancels: [LocalAgentSessionID] = []
        var answers: [(Int, String?)] = []
        var loaded: [LocalAgentSessionID] = []
        var resumed: [LocalAgentSessionID] = []
        var closed = false
    }

    public let info: LocalAgentInfo
    public let events: AsyncStream<LocalAgentEvent>
    private let continuation: AsyncStream<LocalAgentEvent>.Continuation
    private let state = Mutex(State())

    init(info: LocalAgentInfo) {
        self.info = info
        (events, continuation) = AsyncStream.makeStream(bufferingPolicy: .unbounded)
    }

    public var prompts: [Prompt] { state.withLock { $0.prompts } }
    public var servers: [[LocalAgentServer]] { state.withLock { $0.servers } }
    public var cancels: [LocalAgentSessionID] { state.withLock { $0.cancels } }
    public var answers: [(Int, String?)] { state.withLock { $0.answers } }
    public var loaded: [LocalAgentSessionID] { state.withLock { $0.loaded } }
    public var resumed: [LocalAgentSessionID] { state.withLock { $0.resumed } }
    public var isClosed: Bool { state.withLock { $0.closed } }
    public var isInTurn: Bool { state.withLock { $0.turn != nil } }

    public func list(_ sessions: [LocalAgentSessionSummary]) {
        state.withLock { $0.listed = sessions }
    }

    public func failNewSession(with failure: LocalAgentFailure?) {
        state.withLock { $0.newSessionFailure = failure }
    }

    public func emit(_ event: LocalAgentEvent) {
        continuation.yield(event)
    }

    public func endTurn(_ reason: LocalAgentStopReason) {
        state.withLock { state in
            defer { state.turn = nil }
            return state.turn
        }?.resume(returning: reason)
    }

    // The agent's own end.
    public func exit(_ exit: LocalAgentExit) {
        let turn = state.withLock { state in
            defer { state.turn = nil }
            return state.turn
        }
        turn?.resume(throwing: LocalAgentFailure.quit(exit))
        continuation.yield(.exited(exit))
        continuation.finish()
    }

    public func newSession(in folder: String, servers: [LocalAgentServer]) async throws -> LocalAgentSessionID {
        try state.withLock { state in
            state.servers.append(servers)
            if let failure = state.newSessionFailure { throw failure }
            state.sessions += 1
            return LocalAgentSessionID("sess-\(state.sessions)")
        }
    }

    public func load(_ session: LocalAgentSessionID, in folder: String, servers: [LocalAgentServer]) async throws {
        state.withLock { $0.loaded.append(session) }
    }

    public func resume(_ session: LocalAgentSessionID, in folder: String, servers: [LocalAgentServer]) async throws {
        state.withLock { $0.resumed.append(session) }
    }

    public func sessions(in folder: String?) async throws -> [LocalAgentSessionSummary] {
        state.withLock { $0.listed }
    }

    public func prompt(_ prompt: LocalAgentPrompt, in session: LocalAgentSessionID) async throws
        -> LocalAgentStopReason
    {
        try await withCheckedThrowingContinuation { continuation in
            state.withLock { state in
                state.prompts.append(Prompt(prompt: prompt, session: session))
                state.turn = continuation
            }
        }
    }

    public func cancel(_ session: LocalAgentSessionID) async {
        state.withLock { $0.cancels.append(session) }
        endTurn(.cancelled)
    }

    public func answer(_ permission: Int, with option: String?) async {
        state.withLock { $0.answers.append((permission, option)) }
    }

    public func close() async {
        state.withLock { $0.closed = true }
        continuation.finish()
    }
}
