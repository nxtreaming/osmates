import Foundation
import OSMatesDomain

// The agents of the person's that are on this Mac, as their installers left them (ADR-0200).
public protocol LocalAgentFinder: Sendable {
    func installed() -> [LocalAgentProgram]
}

// Starts an agent as the person, with this process's environment and no secret of OSMates', its standard input and
// output one line channel.
public protocol LocalAgentLauncher: Sendable {
    func start(_ program: LocalAgentProgram, in folder: String) throws -> any LocalAgentProcess
}

public protocol LocalAgentProcess: Sendable {
    var channel: any LineChannel { get }
    // Waits for the end of the process.
    func exited() async -> LocalAgentExit
    // SIGTERM, then SIGKILL if it hasn't ended.
    func terminate()
}

// An ACP connection to an agent the client started, which ends with `close()` or the agent's own end
// (https://agentclientprotocol.com/protocol/v1/overview.md).
public protocol LocalAgentConnection: AnyObject, Sendable {
    var info: LocalAgentInfo { get }
    // Ends after `.exited`.
    var events: AsyncStream<LocalAgentEvent> { get }

    func newSession(in folder: String, servers: [LocalAgentServer]) async throws -> LocalAgentSessionID
    // `session/load`, which replays the conversation as events before it returns.
    func load(_ session: LocalAgentSessionID, in folder: String, servers: [LocalAgentServer]) async throws
    // `session/resume`, which replays nothing.
    func resume(_ session: LocalAgentSessionID, in folder: String, servers: [LocalAgentServer]) async throws
    func sessions(in folder: String?) async throws -> [LocalAgentSessionSummary]
    // A turn: returns once the agent ended it.
    func prompt(_ prompt: LocalAgentPrompt, in session: LocalAgentSessionID) async throws -> LocalAgentStopReason
    // Ends the running turn, and answers the agent's open questions with `cancelled`.
    func cancel(_ session: LocalAgentSessionID) async
    // An option of the request, or nil for `cancelled`.
    func answer(_ permission: Int, with option: String?) async
    // Closes the agent's input and ends its process.
    func close() async
}

public struct LocalAgentPrompt: Hashable, Sendable {
    public var text: String
    // Links the agent reads as the turn's context, such as a machine's MCP resource.
    public var links: [Link]

    public struct Link: Hashable, Sendable {
        public var name: String
        public var uri: String

        public init(name: String, uri: String) {
            self.name = name
            self.uri = uri
        }
    }

    public init(text: String, links: [Link] = []) {
        self.text = text
        self.links = links
    }
}

// Starts an agent and initializes its connection.
public protocol LocalAgents: Sendable {
    func connect(_ program: LocalAgentProgram, in folder: String) async throws -> any LocalAgentConnection
}
