import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization
import os

public struct MCPTool: Sendable {
    public var name: String
    public var title: String
    public var description: String
    public var inputSchema: JSONValue
    // `readOnlyHint`, `destructiveHint`, `idempotentHint` and `openWorldHint`.
    public var annotations: JSONValue
    // A long tool, which may answer with a task.
    public var supportsTasks: Bool

    public init(
        name: String,
        title: String,
        description: String,
        inputSchema: JSONValue,
        annotations: JSONValue,
        supportsTasks: Bool = false
    ) {
        self.name = name
        self.title = title
        self.description = description
        self.inputSchema = inputSchema
        self.annotations = annotations
        self.supportsTasks = supportsTasks
    }

    func json(listingTasks: Bool) -> JSONValue {
        var members: [String: JSONValue] = [
            "name": .string(name), "title": .string(title), "description": .string(description),
            "inputSchema": inputSchema, "annotations": annotations,
        ]
        if listingTasks, supportsTasks {
            members["execution"] = ["taskSupport": "optional"]
        }
        return .object(members)
    }
}

// What a tool call produced. Failures the model can act on are results with `isError`, not protocol errors.
public struct MCPToolResult: Sendable {
    public enum Content: Sendable {
        case text(String)
        case image(Data, mimeType: String)
    }

    public var content: [Content]
    public var structuredContent: JSONValue?
    public var isError: Bool

    public init(content: [Content], structuredContent: JSONValue? = nil, isError: Bool = false) {
        self.content = content
        self.structuredContent = structuredContent
        self.isError = isError
    }

    // Every failure carries `error` in its structured content (ADR-0130).
    public static func failure(_ explanation: Explanation) -> MCPToolResult {
        MCPRecovery.result(explanation)
    }

    var json: JSONValue {
        var members: [String: JSONValue] = [
            "content": .array(
                content.map { content in
                    switch content {
                    case .text(let text):
                        ["type": "text", "text": .string(text)]
                    case .image(let data, let mimeType):
                        ["type": "image", "data": .string(data.base64EncodedString()), "mimeType": .string(mimeType)]
                    }
                })
        ]
        // Codex shows the model only the structured content of a result that has some, and drops its image
        // (openai/codex#10334): a result with an image goes without it, its text saying everything, but a failure keeps
        // its error (ADR-0036 point 3, ADR-0130, ADR-0143).
        let hasImage = content.contains { if case .image = $0 { true } else { false } }
        if let structuredContent, isError || !hasImage {
            members["structuredContent"] = structuredContent
        }
        if isError {
            members["isError"] = true
        }
        return .object(members)
    }
}

// What a tool call may do beyond answering.
public struct MCPCallContext: Sendable {
    public enum Tasks: Sendable {
        // The client takes no task.
        case unsupported
        // The client takes a task when the tool does not finish soon.
        case allowed
        // The client asked for a task.
        case required
    }

    public typealias Progress = @Sendable (_ progress: Double, _ total: Double?, _ message: String?) async -> Void

    // How a client takes a link it asks the person to open: none is ever sent to a client that did not declare URL
    // elicitation.
    public enum Elicitation: Sendable {
        case unsupported
        // 2026-07-28: an InputRequiredResult whose input request is a URL elicitation.
        case inputRequest
        // 2025-11-25: the -32042 error, then notifications/elicitation/complete.
        case urlError
    }

    // Nil when the client did not ask for progress.
    public var progress: Progress?
    public var tasks: Tasks
    public var elicitation: Elicitation
    // A 2026-07-28 retry's state, as the server gave it, and the client's answers to its input requests.
    public var requestState: String?
    public var inputResponses: [String: JSONValue]

    public init(
        progress: Progress? = nil, tasks: Tasks = .unsupported, elicitation: Elicitation = .unsupported,
        requestState: String? = nil, inputResponses: [String: JSONValue] = [:]
    ) {
        self.progress = progress
        self.tasks = tasks
        self.elicitation = elicitation
        self.requestState = requestState
        self.inputResponses = inputResponses
    }
}

public enum MCPToolOutcome: Sendable {
    case result(MCPToolResult)
    case task(MCPTask)
    // The call waits for the person: a link for them to open, or only the state to retry with.
    case inputRequired(MCPInputRequired)
    case urlElicitationRequired(MCPURLElicitation)
    // osmatesd is the next build: the call goes, unanswered, to that build's server at the same path (ADR-0093 point
    // 15).
    case handOver
}

public struct MCPInputRequired: Sendable {
    public static let key = "approval"

    // Nil asks the client to retry at once, with `requestState` alone.
    public var url: URL?
    public var message: String
    public var requestState: String

    public init(url: URL?, message: String, requestState: String) {
        self.url = url
        self.message = message
        self.requestState = requestState
    }

    var json: JSONValue {
        var result: [String: JSONValue] = ["resultType": "input_required", "requestState": .string(requestState)]
        if let url {
            result["inputRequests"] = [
                Self.key: [
                    "method": "elicitation/create",
                    "params": ["mode": "url", "url": .string(url.absoluteString), "message": .string(message)],
                ]
            ]
        }
        return .object(result)
    }
}

public struct MCPURLElicitation: Sendable {
    public var id: String
    public var url: URL
    public var message: String
    // Returns once the person answered or the question ended, for notifications/elicitation/complete.
    public var completion: @Sendable () async -> Void

    public init(id: String, url: URL, message: String, completion: @escaping @Sendable () async -> Void) {
        self.id = id
        self.url = url
        self.message = message
        self.completion = completion
    }
}

// A long tool call that goes on after its request has been answered.
public struct MCPTask: Sendable {
    public enum State: Sendable {
        case running, finished, cancelled
    }

    public var id: String
    public var state: State
    public var message: String?
    public var createdAt: Date
    public var updatedAt: Date
    // The tool's result, once it finished.
    public var result: MCPToolResult?

    public init(
        id: String, state: State, message: String? = nil, createdAt: Date, updatedAt: Date,
        result: MCPToolResult? = nil
    ) {
        self.id = id
        self.state = state
        self.message = message
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.result = result
    }
}

public struct MCPResource: Sendable {
    public var uri: String
    public var name: String
    public var title: String
    public var description: String
    public var mimeType: String

    public init(uri: String, name: String, title: String, description: String, mimeType: String) {
        self.uri = uri
        self.name = name
        self.title = title
        self.description = description
        self.mimeType = mimeType
    }

    var json: JSONValue {
        [
            "uri": .string(uri), "name": .string(name), "title": .string(title),
            "description": .string(description), "mimeType": .string(mimeType),
        ]
    }
}

public struct MCPResourceTemplate: Sendable {
    public var uriTemplate: String
    public var name: String
    public var title: String
    public var description: String
    public var mimeType: String

    public init(uriTemplate: String, name: String, title: String, description: String, mimeType: String) {
        self.uriTemplate = uriTemplate
        self.name = name
        self.title = title
        self.description = description
        self.mimeType = mimeType
    }

    var json: JSONValue {
        [
            "uriTemplate": .string(uriTemplate), "name": .string(name), "title": .string(title),
            "description": .string(description), "mimeType": .string(mimeType),
        ]
    }
}

public enum MCPResourceContents: Sendable {
    case text(uri: String, mimeType: String, String)
    case blob(uri: String, mimeType: String, Data)

    var json: JSONValue {
        switch self {
        case .text(let uri, let mimeType, let text):
            ["uri": .string(uri), "mimeType": .string(mimeType), "text": .string(text)]
        case .blob(let uri, let mimeType, let data):
            ["uri": .string(uri), "mimeType": .string(mimeType), "blob": .string(data.base64EncodedString())]
        }
    }
}

public struct MCPResourceNotFound: Error, Sendable {
    public var uri: String

    public init(uri: String) {
        self.uri = uri
    }
}

// MCP 2026-07-28 caching: a private result stays in the cache of the authorization context that asked.
public enum MCPCacheScope: String, Sendable {
    case `public`
    case `private`
}

public enum MCPCacheable: Sendable, Equatable {
    case tools
    case resources
    case resourceTemplates
    case resource(uri: String)
}

// HTTP answers a request's messages on its response and the session's on an older client's GET (ADR-0150 point 5).
public enum MCPRoute: Hashable, Sendable {
    case request(JSONValue)
    case session
}

// The phases of an agent's input, which Instruments and `log stream --signpost` read (ADR-0074 point 16).
let inputPathSignposter = OSSignposter(subsystem: "com.osmates.OSMates", category: "input-path")

// The tools and resources an MCP server serves, and what they do.
public protocol MCPToolbox: Sendable {
    var tools: [MCPTool] { get }
    // Runs a tool. Called only with the name of a tool in `tools`.
    func call(_ name: String, arguments: [String: JSONValue], context: MCPCallContext) async -> MCPToolOutcome
    func task(_ id: String) async -> MCPTask?
    func cancelTask(_ id: String) async -> MCPTask?
    func tasks() async -> [MCPTask]

    var resourceTemplates: [MCPResourceTemplate] { get }
    func resources() async -> [MCPResource]
    func readResource(_ uri: String) async throws -> [MCPResourceContents]
    // Yields each of `uris` whose resource changes, until the stream's consumer stops.
    func changes(of uris: [String]) -> AsyncStream<String>

    // `.public` only for a result that is the same for every caller and holds none of the person's data.
    func cacheScope(of result: MCPCacheable) -> MCPCacheScope

    // Served through the MCP skills extension, each the same for every caller.
    var skills: [MCPSkill] { get }
}

extension MCPToolbox {
    public var skills: [MCPSkill] { [] }
}

// An MCP server that supports both protocol eras (ADR-0012):
//
// - modern (2026-07-28): every request names its version in `_meta`; the server answers `server/discover` and
//   keeps no session;
// - legacy (2025-11-25 and earlier): an `initialize` handshake selects a version for the rest of the connection.
//
// It serves tools, with tasks for the long ones (the 2026-07-28 tasks extension and 2025-11-25's tasks), resources
// with subscriptions, and skills (the skills extension). Requests are handled concurrently, and
// `notifications/cancelled` cancels one.
public actor MCPServer {
    public static let modernVersions = ["2026-07-28"]
    public static let legacyVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    public static let protocolVersionKey = "io.modelcontextprotocol/protocolVersion"
    static let clientCapabilitiesKey = "io.modelcontextprotocol/clientCapabilities"
    static let serverInfoKey = "io.modelcontextprotocol/serverInfo"
    static let clientInfoKey = "io.modelcontextprotocol/clientInfo"
    public static let subscriptionKey = "io.modelcontextprotocol/subscriptionId"
    static let relatedTaskKey = "io.modelcontextprotocol/related-task"
    static let tasksExtension = "io.modelcontextprotocol/tasks"
    static let skillsExtension = "io.modelcontextprotocol/skills"
    // The first legacy version with tasks.
    static let legacyTasksVersion = "2025-11-25"
    // How long a finished task stays readable, and how often a client should ask about it.
    static let taskTTL = 60 * 60 * 1000
    static let pollInterval = 2000
    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "mcp")

    // How long the server waits on what may never answer, such as an osmatesd that launchd cannot spawn (ADR-0012),
    // on a clock tests move.
    public struct Limits: Sendable {
        // The organization's keys, which the answer to a client's first request waits for.
        public var instructions: Duration
        // The calls still running when the input ended; those running after it are answered with an error.
        public var finish: Duration
        public var clock: any Clock<Duration>

        public init(
            instructions: Duration = .seconds(5), finish: Duration = .seconds(60),
            clock: any Clock<Duration> = SuspendingClock()
        ) {
            self.instructions = instructions
            self.finish = finish
            self.clock = clock
        }
    }

    private let toolbox: any MCPToolbox
    private let serverInfo: JSONValue
    private let instructions: String
    private let limits: Limits
    // The organization's keys, read once when a client first asks for the instructions, which they name (ADR-0195).
    // The edition changes nothing in them (ADR-0238).
    private let policy: (any ManagedPolicySource)?
    // A newer release osmatesd found, read with the keys (ADR-0240).
    private let update: (@Sendable () async throws -> ReleaseOffer?)?
    private var policyRead = false
    private var sessionInstructions: String?
    private let send: @Sendable (JSONValue, MCPRoute) async -> Void
    private let reportClient: @Sendable (String) -> Void
    // The version an `initialize` handshake chose for legacy requests on this connection, and what the client
    // declared.
    private var legacyVersion: String?
    private var legacyCapabilities: JSONValue?
    // Watches for questions a 2025-11-25 client was sent to, which end with the connection.
    private var completions: [Task<Void, Never>] = []
    private var running: [JSONValue: Task<Void, Never>] = [:]
    // Requests cancelled whose tasks have not ended: their ids stay taken until then, so an id has one task at most.
    private var cancelled: Set<JSONValue> = []
    // Requests whose answer is on its way, which no error may follow.
    private var answering: Set<JSONValue> = []
    // A legacy client's subscriptions, which belong to its connection.
    private var subscribed: Set<String> = []
    private var subscriptionStream: Task<Void, Never>?
    // What a handoff to the next build takes: the session's lines, the refused calls and the lines that came after;
    // a process hands over once, and a resumed one drops its answers to the lines already answered (ADR-0093 point 15).
    private var session = MCPSessionLines()
    private var handoff: (refused: [(line: Data, id: JSONValue)], after: [Data])?
    private var handoffReady: CheckedContinuation<Void, Never>?
    private var handsOver = true
    private var answeredBefore: Set<JSONValue> = []

    // `send` writes one message to the client; the transport keeps the messages whole and in order.
    public init(
        toolbox: any MCPToolbox,
        name: String,
        version: String,
        instructions: String,
        policy: (any ManagedPolicySource)? = nil,
        update: (@Sendable () async throws -> ReleaseOffer?)? = nil,
        limits: Limits = Limits(),
        clientName: @escaping @Sendable (String) -> Void = { _ in },
        send: @escaping @Sendable (JSONValue) async -> Void
    ) {
        self.init(
            toolbox: toolbox, name: name, version: version, instructions: instructions, policy: policy,
            update: update, limits: limits, clientName: clientName, routing: { message, _ in await send(message) })
    }

    // `routing` also says which exchange each message belongs to.
    public init(
        toolbox: any MCPToolbox,
        name: String,
        version: String,
        instructions: String,
        policy: (any ManagedPolicySource)? = nil,
        update: (@Sendable () async throws -> ReleaseOffer?)? = nil,
        limits: Limits = Limits(),
        clientName: @escaping @Sendable (String) -> Void = { _ in },
        routing send: @escaping @Sendable (JSONValue, MCPRoute) async -> Void
    ) {
        self.toolbox = toolbox
        serverInfo = ["name": .string(name), "version": .string(version)]
        self.instructions = instructions
        self.limits = limits
        self.policy = policy
        self.update = update
        reportClient = clientName
        self.send = send
    }

    // Handles one message from the client. Requests run in their own task, so a slow tool call does not hold up
    // the next message.
    public func receive(_ data: Data) async {
        if handoff != nil {
            handoff?.after.append(data)
            return
        }
        let message: JSONRPCMessage
        do {
            message = try JSONRPCMessage(parsing: data)
        } catch {
            await send(JSONRPCMessage.error(error, id: nil), .session)
            return
        }
        guard let method = message.method else { return }  // Clients do not answer requests; ignore responses.
        // MCP forbids reusing an id in a session; a second request under a running one's id, cancelled or not, would
        // take its place.
        if let id = message.id, running[id] != nil || cancelled.contains(id) {
            let shown =
                id.stringValue ?? id.intValue.map(String.init)
                ?? String(decoding: (try? JSONEncoder().encode(id)) ?? Data(), as: UTF8.self)
            await send(
                JSONRPCMessage.error(
                    JSONRPCError(
                        code: JSONRPCError.invalidRequest,
                        message: "Request \(shown) is still running; each request needs an id of its own."),
                    id: id), .request(id))
            return
        }
        keep(data, method: method, id: message.id, params: message.params)
        guard let id = message.id else {
            notify(method, params: message.params)
            return
        }
        // The lines after a handshake take its version even while its reply still waits for the instructions.
        if method == "initialize" {
            agree(message.params)
        }
        let call = method == "tools/call" ? listedTool(message.params?["name"]?.stringValue) : nil
        running[id] = Task {
            let interval = call.map { tool in
                inputPathSignposter.beginInterval(
                    "call", id: inputPathSignposter.makeSignpostID(), "\(tool, privacy: .public)")
            }
            defer {
                if let interval { inputPathSignposter.endInterval("call", interval) }
            }
            let response: JSONValue?
            do {
                response = try await self.respond(to: method, params: message.params, id: id).map {
                    JSONRPCMessage.result($0, id: id)
                }
            } catch is HandOver {
                self.refuse(data, id: id)
                return
            } catch let error as JSONRPCError {
                response = JSONRPCMessage.error(error, id: id)
            } catch {
                response = JSONRPCMessage.error(
                    JSONRPCError(code: JSONRPCError.internalError, message: GuestData.text(of: error)), id: id)
            }
            // A cancelled request gets no response, nor one the process before a handoff gave.
            if let response, !Task.isCancelled, self.answeredBefore.remove(id) == nil {
                self.answering.insert(id)
                await self.send(response, .request(id))
            }
            self.finished(id)
        }
    }

    // A signpost carries a tool's name only when the toolbox lists it: the client's text is not OSMates'.
    private func listedTool(_ name: String?) -> String {
        guard let name, toolbox.tools.contains(where: { $0.name == name }) else { return "unknown" }
        return name
    }

    private func finished(_ id: JSONValue) {
        running[id] = nil
        answering.remove(id)
        cancelled.remove(id)
        checkHandoff()
    }

    // MARK: - A handoff to the next build (ADR-0093 point 15)

    private struct HandOver: Error {}

    private func keep(_ data: Data, method: String, id: JSONValue?, params: JSONValue?) {
        switch method {
        case "initialize":
            if let id, let line = try? JSONDecoder().decode(JSONValue.self, from: data) {
                session.initialize = (line, id)
            }
        case "notifications/initialized":
            session.initialized = data
        case "logging/setLevel":
            if let id { session.setLevel = (data, id) }
        case "resources/subscribe":
            if let id, let uri = params?["uri"]?.stringValue { session.subscriptions[uri] = (data, id) }
        case "resources/unsubscribe":
            if let uri = params?["uri"]?.stringValue { session.subscriptions[uri] = nil }
        case "subscriptions/listen":
            if let id { session.listens[id] = data }
        case "notifications/cancelled":
            if let id = params?["requestId"] { session.listens[id] = nil }
        default:
            break
        }
    }

    private func refuse(_ data: Data, id: JSONValue) {
        running[id] = nil
        // The client cancelled it, so the next process does not run it.
        guard cancelled.remove(id) == nil else {
            checkHandoff()
            return
        }
        if handoff == nil {
            handoff = ([], [])
        }
        handoff?.refused.append((data, id))
        checkHandoff()
    }

    // Once every other call ended; a subscription goes on in the next process.
    private func checkHandoff() {
        guard let handoff, let ready = handoffReady else { return }
        let refused = Set(handoff.refused.map(\.id))
        let listens = Set(session.listens.keys)
        guard running.keys.allSatisfy({ refused.contains($0) || listens.contains($0) }) else { return }
        handoffReady = nil
        ready.resume()
    }

    // Returns once a call met the next build and every other call ended.
    public func waitForHandoff() async {
        await withCheckedContinuation { continuation in
            handoffReady = continuation
            checkHandoff()
        }
    }

    // Its lines without calls, for the next helper to replay (ADR-0150 point 9).
    public func sessionHandoff() -> MCPHandoff {
        let (lines, answered) = session.lines(agreed: legacyVersion)
        return MCPHandoff(lines: lines.map { String(decoding: $0, as: UTF8.self) }, answered: answered, unread: Data())
    }

    // What the next process replays, with the lines received since the handoff began.
    public func takeHandoff() -> MCPHandoff {
        let (lines, answered) = session.lines(agreed: legacyVersion)
        let refused = handoff?.refused ?? []
        let after = handoff?.after ?? []
        return MCPHandoff(
            lines: (lines + refused.map(\.line)).map { String(decoding: $0, as: UTF8.self) }, answered: answered,
            unread: after.reduce(into: Data()) { $0 += $1 + Data("\n".utf8) })
    }

    // The next process could not take the session: the refused calls are answered with why, and the lines that came
    // meanwhile are handled here, which hands over no more.
    public func abandonHandoff(because reason: String) async {
        handsOver = false
        let refused = handoff?.refused ?? []
        let after = handoff?.after ?? []
        handoff = nil
        for (_, id) in refused {
            await send(
                JSONRPCMessage.error(
                    JSONRPCError(code: JSONRPCError.internalError, message: reason), id: id), .request(id))
        }
        for line in after {
            await receive(line)
        }
    }

    // A process started with a handoff replays the session's lines, without the answers given before; when the replayed
    // initialize does not agree the same version, the refused calls are answered with why instead.
    public func resume(_ handoff: MCPHandoff) async {
        handsOver = false
        answeredBefore = Set(handoff.answered)
        let lines = handoff.lines.map { Data($0.utf8) }
        let agreed = session.initialize == nil ? Self.requestedVersion(in: lines.first) : nil
        for line in lines {
            let message = try? JSONRPCMessage(parsing: line)
            let isRefused =
                message?.id.map { !answeredBefore.contains($0) } ?? false
                && message?.method != "subscriptions/listen"
            if isRefused, let agreed, legacyVersion != agreed, let id = message?.id {
                await send(
                    JSONRPCMessage.error(
                        JSONRPCError(
                            code: JSONRPCError.internalError,
                            message: "OSMates was updated, and its new MCP server does not speak \(agreed)."),
                        id: id), .request(id))
                continue
            }
            await receive(line)
        }
    }

    private static func requestedVersion(in line: Data?) -> String? {
        guard let line, let message = try? JSONRPCMessage(parsing: line), message.method == "initialize" else {
            return nil
        }
        return message.params?["protocolVersion"]?.stringValue
    }

    // A client that closes its end after its last request still gets each response that comes within the limit.
    public func finish() async {
        subscriptionStream?.cancel()
        for completion in completions {
            completion.cancel()
        }
        for (id, task) in running where listening.contains(id) {
            task.cancel()
        }
        await waitForRunning(on: limits.clock)
        await answerRunning(
            because: "The input ended, and this request did not finish within \(limits.finish.spoken).",
            except: listening)
    }

    private func waitForRunning<C: Clock<Duration>>(on clock: C) async {
        let deadline = clock.now.advanced(by: limits.finish)
        while clock.now < deadline, let task = running.values.first {
            let left = clock.now.duration(to: deadline)
            guard (try? await withDeadline(left, on: clock) { await task.value }) != nil else { break }
        }
    }

    // All are cancelled before the first error goes, so none of them answers too.
    private func answerRunning(because reason: String, except kept: Set<JSONValue>) async {
        let late = running.keys.filter { !kept.contains($0) && !cancelled.contains($0) && !answering.contains($0) }
        for id in late {
            running[id]?.cancel()
            cancelled.insert(id)
        }
        for id in late {
            await send(
                JSONRPCMessage.error(JSONRPCError(code: JSONRPCError.internalError, message: reason), id: id),
                .request(id))
        }
    }

    // The session is over: every request is cancelled and nothing more answers, without waiting for any of them, which
    // may be what called this.
    public func stop() {
        subscriptionStream?.cancel()
        for completion in completions {
            completion.cancel()
        }
        for (id, task) in running {
            task.cancel()
            cancelled.insert(id)
        }
    }

    // The session goes to the next process: lines from now on wait for it, the calls running get `limit` to answer, and
    // those still running then are cancelled and answered with `reason`. A listen goes on in the next process.
    public func settle(within limit: Duration, because reason: String) async {
        if handoff == nil {
            handoff = ([], [])
        }
        let calls = running.filter { session.listens[$0.key] == nil }
        let settled = Settled()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            Task {
                for task in calls.values {
                    await task.value
                }
                if settled.claim() { continuation.resume() }
            }
            Task {
                try? await Task.sleep(for: limit)
                if settled.claim() { continuation.resume() }
            }
        }
        await answerRunning(because: reason, except: Set(session.listens.keys))
    }

    private final class Settled: Sendable {
        private let done = Mutex(false)

        func claim() -> Bool {
            done.withLock { done in
                defer { done = true }
                return !done
            }
        }
    }

    private var listening: Set<JSONValue> = []

    private func notify(_ method: String, params: JSONValue?) {
        if method == "notifications/cancelled", let id = params?["requestId"] {
            if let task = running.removeValue(forKey: id) {
                task.cancel()
                cancelled.insert(id)
            }
            listening.remove(id)
        }
        // notifications/initialized and others need no action.
    }

    private struct Request {
        var version: String
        var isModern: Bool
        var capabilities: JSONValue?
    }

    private func classify(_ method: String, params: JSONValue?) throws -> Request {
        let meta = params?["_meta"]
        if meta?[Self.protocolVersionKey] != nil || meta?[Self.clientCapabilitiesKey] != nil {
            // A modern request: both fields are required, and their absence makes it malformed.
            guard let requested = meta?[Self.protocolVersionKey]?.stringValue,
                let capabilities = meta?[Self.clientCapabilitiesKey], capabilities.objectValue != nil
            else {
                throw JSONRPCError(
                    code: JSONRPCError.invalidParams,
                    message: "_meta needs \(Self.protocolVersionKey) and \(Self.clientCapabilitiesKey).")
            }
            guard Self.modernVersions.contains(requested) || Self.legacyVersions.contains(requested) else {
                throw JSONRPCError(
                    code: JSONRPCError.unsupportedProtocolVersion,
                    message: "Unsupported protocol version",
                    data: [
                        "supported": .array((Self.modernVersions + Self.legacyVersions).map(JSONValue.string)),
                        "requested": .string(requested),
                    ]
                )
            }
            if let client = meta?[Self.clientInfoKey]?["name"]?.stringValue {
                reportClient(client)
            }
            return Request(
                version: requested, isModern: Self.modernVersions.contains(requested), capabilities: capabilities)
        }
        if let legacyVersion {
            return Request(version: legacyVersion, isModern: false, capabilities: legacyCapabilities)
        }
        if method == "server/discover" {
            return Request(version: Self.modernVersions[0], isModern: true, capabilities: nil)
        }
        throw JSONRPCError(
            code: JSONRPCError.invalidParams,
            message:
                "The request names no protocol version. Send \(Self.protocolVersionKey) in _meta (2026-07-28), "
                + "or initialize first (\(Self.legacyVersions.joined(separator: ", "))).")
    }

    // Every request osmatesd gets while this answers carries the tool, or the method, and the request's id, which the
    // audit trail records (ADR-0098 point 13).
    private func respond(to method: String, params: JSONValue?, id: JSONValue) async throws -> JSONValue? {
        let name = method == "tools/call" ? params?["name"]?.stringValue ?? method : method
        let call = id.intValue.map(String.init) ?? id.stringValue ?? ""
        return try await AuditContext.$tool.withValue(AuditToolCall(name: name, call: call)) {
            try await answer(method, params: params, id: id)
        }
    }

    // Nil when the request ends without a response, as a subscription the client cancelled does.
    private func answer(_ method: String, params: JSONValue?, id: JSONValue) async throws -> JSONValue? {
        if method == "initialize" {
            return initialize(params, instructions: await sessionsInstructions())
        }
        let request = try classify(method, params: params)
        Self.logger.info("\(method, privacy: .public) (\(request.version, privacy: .public))")
        let isModern = request.isModern
        let legacyTasks = !isModern && request.version == Self.legacyTasksVersion
        let modernTasks = isModern && request.capabilities?["extensions"]?[Self.tasksExtension] != nil
        // Every modern client finds skills in server/discover, where the extension declares them; a legacy client
        // gets them when its initialize asked (ADR-0241).
        let skills =
            isModern || request.capabilities?["extensions"]?[Self.skillsExtension] != nil ? toolbox.skills : []

        var result: JSONValue
        var scope = MCPCacheScope.public
        switch method {
        case "server/discover":
            var extensions: [String: JSONValue] = [Self.tasksExtension: [:]]
            if !skills.isEmpty {
                extensions[Self.skillsExtension] = [:]
            }
            result = [
                "supportedVersions": .array((Self.modernVersions + Self.legacyVersions).map(JSONValue.string)),
                "capabilities": ["tools": [:], "resources": ["subscribe": true], "extensions": .object(extensions)],
                "instructions": .string(await sessionsInstructions()),
            ]
        case "ping" where !isModern:
            result = [:]
        case "tools/list":
            result = ["tools": .array(toolbox.tools.map { $0.json(listingTasks: legacyTasks) })]
            scope = toolbox.cacheScope(of: .tools)
        case "tools/call":
            return try await callTool(
                params, id: id, request: request, legacyTasks: legacyTasks, modernTasks: modernTasks)
        case "tasks/get", "tasks/cancel", "tasks/update", "tasks/result", "tasks/list":
            return try await task(method, params: params, isModern: isModern, enabled: modernTasks || legacyTasks)
        case "resources/list":
            result = ["resources": .array(await toolbox.resources().map(\.json))]
            scope = toolbox.cacheScope(of: .resources)
        case "resources/templates/list":
            result = ["resourceTemplates": .array(toolbox.resourceTemplates.map(\.json))]
            scope = toolbox.cacheScope(of: .resourceTemplates)
        case "skills/list" where !skills.isEmpty:
            result = ["skills": .array(skills.map(\.entry))]
        case "skills/get" where !skills.isEmpty:
            guard let uri = params?["uri"]?.stringValue else {
                throw JSONRPCError(code: JSONRPCError.invalidParams, message: "skills/get needs a uri.")
            }
            guard let skill = skills.first(where: { $0.uri == uri }) else {
                throw JSONRPCError(
                    code: JSONRPCError.invalidParams, message: "There is no skill \(uri).", data: ["uri": .string(uri)])
            }
            result = ["skill": skill.entry]
        case "resources/read":
            guard let uri = params?["uri"]?.stringValue else {
                throw JSONRPCError(code: JSONRPCError.invalidParams, message: "resources/read needs a uri.")
            }
            if let contents = skills.lazy.compactMap({ $0.contents(of: uri) }).first {
                result = ["contents": [contents.json]]
                break
            }
            do {
                result = ["contents": .array(try await toolbox.readResource(uri).map(\.json))]
                scope = toolbox.cacheScope(of: .resource(uri: uri))
            } catch let error as MCPResourceNotFound {
                throw JSONRPCError(
                    code: JSONRPCError.invalidParams, message: "There is no resource \(error.uri).",
                    data: ["uri": .string(error.uri)])
            }
        case "resources/subscribe" where !isModern, "resources/unsubscribe" where !isModern:
            guard let uri = params?["uri"]?.stringValue else {
                throw JSONRPCError(code: JSONRPCError.invalidParams, message: "\(method) needs a uri.")
            }
            if method == "resources/subscribe" { subscribed.insert(uri) } else { subscribed.remove(uri) }
            followSubscriptions()
            result = [:]
        case "subscriptions/listen" where isModern:
            await listen(params, id: id)
            return nil
        default:
            throw JSONRPCError(code: JSONRPCError.methodNotFound, message: "\(method) is not supported.")
        }
        return complete(result, isModern: isModern, cached: scope)
    }

    // Modern results say what kind of result they are; lists and reads also say who may cache them and how long.
    private func complete(_ result: JSONValue, isModern: Bool, cached scope: MCPCacheScope? = nil) -> JSONValue {
        guard isModern else { return result }
        var members: JSONValue = ["resultType": "complete", "_meta": [Self.serverInfoKey: serverInfo]]
        if let scope {
            members = members.merging(["ttlMs": 0, "cacheScope": .string(scope.rawValue)])
        }
        return result.merging(members)
    }

    private func callTool(
        _ params: JSONValue?, id: JSONValue, request: Request, legacyTasks: Bool, modernTasks: Bool
    ) async throws -> JSONValue {
        guard let name = params?["name"]?.stringValue, let tool = toolbox.tools.first(where: { $0.name == name }) else {
            throw JSONRPCError(
                code: JSONRPCError.invalidParams,
                message: "Unknown tool \(params?["name"]?.stringValue ?? "(none)").")
        }
        let wantsTask = params?["task"] != nil
        if wantsTask, !legacyTasks || !tool.supportsTasks {
            throw JSONRPCError(code: JSONRPCError.methodNotFound, message: "\(name) does not run as a task.")
        }
        let tasks: MCPCallContext.Tasks =
            wantsTask ? .required : modernTasks && tool.supportsTasks ? .allowed : .unsupported
        var reporter: ProgressReporter?
        var progress: MCPCallContext.Progress?
        if let token = params?["_meta"]?["progressToken"] {
            let send = send
            let created = ProgressReporter(token: token) { await send($0, .request(id)) }
            reporter = created
            progress = { value, total, message in await created.report(value, total: total, message: message) }
        }
        let context = MCPCallContext(
            progress: progress, tasks: tasks, elicitation: Self.elicitation(of: request),
            requestState: request.isModern ? params?["requestState"]?.stringValue : nil,
            inputResponses: request.isModern ? params?["inputResponses"]?.objectValue ?? [:] : [:])
        let outcome = await toolbox.call(name, arguments: params?["arguments"]?.objectValue ?? [:], context: context)
        // No progress may follow the response.
        reporter?.close()
        switch outcome {
        case .handOver where handsOver:
            throw HandOver()
        case .handOver:
            let result = MCPToolResult.failure(
                Explanation(
                    code: ServiceError.EncodedCase.otherBuild.rawValue,
                    problem: "OSMates was updated while this session ran.",
                    suggestion: "Restart the client's OSMates server.", kind: .temporary))
            return complete(result.json, isModern: request.isModern)
        case .result(let result):
            return complete(result.json, isModern: request.isModern)
        case .task(let task) where request.isModern:
            return task.json(isModern: true).merging(["resultType": "task"])
        case .task(let task):
            return ["task": task.json(isModern: false)]
        case .inputRequired(let input):
            return input.json.merging(["_meta": [Self.serverInfoKey: serverInfo]])
        case .urlElicitationRequired(let elicitation):
            let send = send
            completions.append(
                Task {
                    await elicitation.completion()
                    guard !Task.isCancelled else { return }
                    await send(
                        [
                            "jsonrpc": "2.0", "method": "notifications/elicitation/complete",
                            "params": ["elicitationId": .string(elicitation.id)],
                        ], .session)
                })
            throw JSONRPCError(
                code: JSONRPCError.urlElicitationRequired, message: "This request waits for the person on the Mac.",
                data: [
                    "elicitations": [
                        [
                            "mode": "url", "elicitationId": .string(elicitation.id),
                            "url": .string(elicitation.url.absoluteString), "message": .string(elicitation.message),
                        ]
                    ]
                ])
        }
    }

    // URL elicitation only for a client that declared it: in a request's _meta (2026-07-28) or at initialize.
    private static func elicitation(of request: Request) -> MCPCallContext.Elicitation {
        guard request.capabilities?["elicitation"]?["url"] != nil else { return .unsupported }
        if request.isModern { return .inputRequest }
        return request.version == legacyTasksVersion ? .urlError : .unsupported
    }

    private static let modernTaskMethods: Set = ["tasks/get", "tasks/update", "tasks/cancel"]
    private static let legacyTaskMethods: Set = ["tasks/get", "tasks/cancel", "tasks/result", "tasks/list"]

    private func task(_ method: String, params: JSONValue?, isModern: Bool, enabled: Bool) async throws -> JSONValue {
        guard (isModern ? Self.modernTaskMethods : Self.legacyTaskMethods).contains(method) else {
            throw JSONRPCError(code: JSONRPCError.methodNotFound, message: "\(method) is not supported.")
        }
        guard enabled else {
            throw JSONRPCError(
                code: JSONRPCError.missingCapability, message: "Missing required client capability",
                data: ["requiredCapabilities": ["extensions": .object([Self.tasksExtension: [:]])]])
        }
        if method == "tasks/list" {
            return ["tasks": .array(await toolbox.tasks().map { $0.json(isModern: false) })]
        }
        guard let id = params?["taskId"]?.stringValue else {
            throw JSONRPCError(code: JSONRPCError.invalidParams, message: "\(method) needs a taskId.")
        }
        let unknown = JSONRPCError(code: JSONRPCError.invalidParams, message: "Failed to retrieve task: Task not found")
        switch method {
        case "tasks/get":
            guard let task = await toolbox.task(id) else { throw unknown }
            return isModern ? complete(task.detailedJSON, isModern: true) : task.json(isModern: false)
        case "tasks/cancel":
            guard let task = await toolbox.cancelTask(id) else { throw unknown }
            return isModern ? complete([:], isModern: true) : task.json(isModern: false)
        case "tasks/update":
            guard params?["inputResponses"]?.objectValue != nil else {
                throw JSONRPCError(code: JSONRPCError.invalidParams, message: "tasks/update needs inputResponses.")
            }
            guard await toolbox.task(id) != nil else { throw unknown }
            // No task of OSMates asks for input, so no key is outstanding and every response is ignored.
            return complete([:], isModern: true)
        case "tasks/result":
            while true {
                guard let task = await toolbox.task(id) else { throw unknown }
                if task.state != .running {
                    let result =
                        task.result
                        ?? MCPRecovery.result(
                            JobID(id).map { ServiceError.jobCancelled($0).explanation }
                                ?? Explanation(problem: "The task was cancelled."),
                            merging: ["job": .string(id), "state": "cancelled"])
                    return result.json.merging(["_meta": [Self.relatedTaskKey: ["taskId": .string(id)]]])
                }
                try await Task.sleep(for: .milliseconds(Self.pollInterval / 4))
            }
        default:
            throw JSONRPCError(code: JSONRPCError.methodNotFound, message: "\(method) is not supported.")
        }
    }

    // A modern subscription: acknowledged first, then a notification for each change, until the client cancels it.
    private func listen(_ params: JSONValue?, id: JSONValue) async {
        let uris = params?["notifications"]?["resourceSubscriptions"]?.arrayValue?.compactMap(\.stringValue) ?? []
        listening.insert(id)
        await send(
            [
                "jsonrpc": "2.0", "method": "notifications/subscriptions/acknowledged",
                "params": [
                    "_meta": [Self.subscriptionKey: id],
                    "notifications": ["resourceSubscriptions": .array(uris.map(JSONValue.string))],
                ],
            ], .request(id))
        for await uri in toolbox.changes(of: uris) {
            guard !Task.isCancelled else { return }
            await send(
                [
                    "jsonrpc": "2.0", "method": "notifications/resources/updated",
                    "params": ["_meta": [Self.subscriptionKey: id], "uri": .string(uri)],
                ], .request(id))
        }
    }

    // A legacy client's subscriptions notify without a subscription id, for as long as the connection lasts.
    private func followSubscriptions() {
        subscriptionStream?.cancel()
        let uris = Array(subscribed)
        guard !uris.isEmpty else {
            subscriptionStream = nil
            return
        }
        let (toolbox, send) = (toolbox, send)
        subscriptionStream = Task {
            for await uri in toolbox.changes(of: uris) {
                guard !Task.isCancelled else { return }
                await send(
                    ["jsonrpc": "2.0", "method": "notifications/resources/updated", "params": ["uri": .string(uri)]],
                    .session)
            }
        }
    }

    // A legacy client's handshake: the version it asked for, or the newest legacy version.
    private static func agreedVersion(_ params: JSONValue?) -> String {
        let requested = params?["protocolVersion"]?.stringValue ?? ""
        return legacyVersions.contains(requested) ? requested : legacyVersions[0]
    }

    // What a handshake sets for the rest of the connection.
    private func agree(_ params: JSONValue?) {
        let version = Self.agreedVersion(params)
        legacyVersion = version
        legacyCapabilities = params?["capabilities"]
        let client = params?["clientInfo"]?["name"]?.stringValue ?? "unknown"
        if let name = params?["clientInfo"]?["name"]?.stringValue {
            reportClient(name)
        }
        let requested = params?["protocolVersion"]?.stringValue ?? ""
        Self.logger.info(
            "initialize from \(client, privacy: .public): asked \(requested, privacy: .public), using \(version, privacy: .public)"
        )
    }

    private func initialize(_ params: JSONValue?, instructions: String) -> JSONValue {
        let version = Self.agreedVersion(params)
        var capabilities: JSONValue = [
            "tools": ["listChanged": false], "resources": ["subscribe": true, "listChanged": false],
        ]
        if version == Self.legacyTasksVersion {
            capabilities = capabilities.merging([
                "tasks": ["list": [:], "cancel": [:], "requests": ["tools": ["call": [:]]]]
            ])
        }
        if params?["capabilities"]?["extensions"]?[Self.skillsExtension] != nil, !toolbox.skills.isEmpty {
            capabilities = capabilities.merging(["extensions": [Self.skillsExtension: [:]]])
        }
        return [
            "protocolVersion": .string(version),
            "capabilities": capabilities,
            "serverInfo": serverInfo,
            "instructions": .string(instructions),
        ]
    }

    // A source that fails or is late adds nothing, as a Mac no organization manages has no keys.
    private func sessionsInstructions() async -> String {
        guard policy != nil || update != nil else { return instructions }
        if !policyRead {
            policyRead = true
            let (policy, update, limit, clock) = (policy, update, limits.instructions, limits.clock)
            async let managed = Self.read(policy, within: limit, on: clock) { try await $0.managedPolicy() }
            async let offer = Self.read(update, within: limit, on: clock) { try await $0() }
            var parts = [instructions]
            if let summary = await managed?.summary {
                parts += [summary, VirtualMachineToolbox.managedSentence]
            }
            if let offer = await offer {
                parts.append(VirtualMachineToolbox.updateSentence(offer))
            }
            sessionInstructions = parts.joined(separator: " ")
        }
        return sessionInstructions ?? instructions
    }

    private static func read<Source: Sendable, Value: Sendable>(
        _ source: Source?, within limit: Duration, on clock: any Clock<Duration>,
        _ read: @escaping @Sendable (Source) async throws -> Value?
    ) async -> Value? {
        guard let source else { return nil }
        return (try? await withDeadline(limit, on: clock) { try await read(source) }) ?? nil
    }
}

// Progress for one request: only while it runs, and only forward.
private final class ProgressReporter: Sendable {
    private let token: JSONValue
    private let send: @Sendable (JSONValue) async -> Void
    private let state = Mutex<(open: Bool, last: Double?)>((true, nil))

    init(token: JSONValue, send: @escaping @Sendable (JSONValue) async -> Void) {
        self.token = token
        self.send = send
    }

    func report(_ progress: Double, total: Double?, message: String?) async {
        let accepted = state.withLock { state in
            guard state.open, state.last.map({ progress > $0 }) ?? true else { return false }
            state.last = progress
            return true
        }
        guard accepted else { return }
        var params: [String: JSONValue] = ["progressToken": token, "progress": .number(progress)]
        params["total"] = total.map(JSONValue.number)
        params["message"] = message.map(JSONValue.string)
        await send(["jsonrpc": "2.0", "method": "notifications/progress", "params": .object(params)])
    }

    func close() {
        state.withLock { $0.open = false }
    }
}

extension MCPTask {
    private static let dates = Date.ISO8601FormatStyle()

    func status(isModern: Bool) -> String {
        switch state {
        case .running: "working"
        case .cancelled: "cancelled"
        case .finished: isModern || result?.isError != true ? "completed" : "failed"
        }
    }

    func json(isModern: Bool) -> JSONValue {
        var members: [String: JSONValue] = [
            "taskId": .string(id), "status": .string(status(isModern: isModern)),
            "createdAt": .string(createdAt.formatted(Self.dates)),
            "lastUpdatedAt": .string(updatedAt.formatted(Self.dates)),
            isModern ? "ttlMs" : "ttl": .number(Double(MCPServer.taskTTL)),
            isModern ? "pollIntervalMs" : "pollInterval": .number(Double(MCPServer.pollInterval)),
        ]
        members["statusMessage"] = message.map(JSONValue.string)
        return .object(members)
    }

    // A finished task carries the tool's result.
    var detailedJSON: JSONValue {
        guard state == .finished, let result else { return json(isModern: true) }
        return json(isModern: true).merging(["result": result.json])
    }
}

extension JSONValue {
    // The object with `other`'s members added.
    func merging(_ other: JSONValue) -> JSONValue {
        guard case .object(var members) = self, case .object(let added) = other else { return self }
        members.merge(added) { _, new in new }
        return .object(members)
    }
}
