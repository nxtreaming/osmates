import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// An ACP agent in memory that speaks the wire format a real one does: it answers initialize and the session methods
// from its options, runs each prompt through `turn`, and exits when its input ends or `exit` is called (ADR-0200).
public final class FakeACPAgent: LocalAgentLauncher, Sendable {
    public struct Options: Sendable {
        public var protocolVersion = 1
        // `agentCapabilities` as JSON.
        public var capabilities = "{}"
        public var authMethods = "[]"
        public var session = "sess-1"
        // `session/new` fails with this JSON-RPC error code and message.
        public var newSessionError: (code: Int, message: String)?
        // `session/list`'s `sessions` as JSON, one page.
        public var listed = "[]"
        // The updates `session/load` replays, as JSON.
        public var history: [String] = []
        // Lines written on its standard output before the first answer, such as a log line a broken agent prints.
        public var noise: [String] = []

        public init() {}
    }

    // A prompt turn the agent runs, which returns its stop reason.
    public typealias Turn = @Sendable (FakeACPTurn) async -> String

    private struct State {
        var options: Options
        var turn: Turn
        var processes: [FakeACPProcess] = []
        var refusesStart = false
    }

    private let state: Mutex<State>

    public init(options: Options = Options(), turn: @escaping Turn = { _ in "end_turn" }) {
        state = Mutex(State(options: options, turn: turn))
    }

    var options: Options { state.withLock { $0.options } }
    var turn: Turn { state.withLock { $0.turn } }

    public var process: FakeACPProcess? { state.withLock { $0.processes.last } }

    public var started: [String] { state.withLock { $0.processes.map(\.folder) } }

    public func refuseStart() {
        state.withLock { $0.refusesStart = true }
    }

    public func start(_ program: LocalAgentProgram, in folder: String) throws -> any LocalAgentProcess {
        let refuses = state.withLock { $0.refusesStart }
        if refuses {
            throw LocalAgentFailure.cannotStart(program: program.name, reason: "refused by the test")
        }
        let process = FakeACPProcess(agent: self, folder: folder)
        state.withLock { $0.processes.append(process) }
        for line in options.noise {
            process.write(line)
        }
        return process
    }
}

// What the agent read and wrote, and its end.
public final class FakeACPProcess: LocalAgentProcess {
    let folder: String
    private let agent: FakeACPAgent
    private let pipe: FakeACPChannel
    private let state = Mutex(State())

    private struct Waiters {
        var waiting: [CheckedContinuation<LocalAgentExit, Never>]
        var answers: [CheckedContinuation<String?, Never>]
        var cancels: [CheckedContinuation<Void, Never>]
    }

    private struct State {
        var received: [Data] = []
        var exit: LocalAgentExit?
        var waiting: [CheckedContinuation<LocalAgentExit, Never>] = []
        var answers: [String: CheckedContinuation<String?, Never>] = [:]
        var cancelled: Set<String> = []
        var cancelWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]
        var terminated = false
        var nextQuestion = 0
    }

    init(agent: FakeACPAgent, folder: String) {
        self.agent = agent
        self.folder = folder
        pipe = FakeACPChannel()
        pipe.process = self
    }

    public var channel: any LineChannel { pipe }

    // Every message the client sent, as JSON objects.
    public var received: [[String: Any]] {
        state.withLock { $0.received }.compactMap { Self.object($0) }
    }

    public var methods: [String] {
        received.compactMap { $0["method"] as? String }
    }

    public func params(of method: String) -> [[String: Any]] {
        received.filter { $0["method"] as? String == method }.compactMap { $0["params"] as? [String: Any] }
    }

    // Replies the client sent to the agent's requests.
    public var responses: [[String: Any]] {
        received.filter { $0["method"] == nil }
    }

    public var wasTerminated: Bool { state.withLock { $0.terminated } }

    public func exited() async -> LocalAgentExit {
        await withCheckedContinuation { continuation in
            let exit = state.withLock { state -> LocalAgentExit? in
                if state.exit == nil { state.waiting.append(continuation) }
                return state.exit
            }
            if let exit { continuation.resume(returning: exit) }
        }
    }

    public func terminate() {
        state.withLock { $0.terminated = true }
        exit(LocalAgentExit(signal: SIGTERM))
    }

    // The agent's own end, as a crash or a quit.
    public func exit(_ exit: LocalAgentExit) {
        let waiters = state.withLock { state -> Waiters? in
            guard state.exit == nil else { return nil }
            state.exit = exit
            defer {
                state.waiting = []
                state.answers = [:]
                state.cancelWaiters = [:]
            }
            return Waiters(
                waiting: state.waiting, answers: Array(state.answers.values),
                cancels: state.cancelWaiters.values.flatMap { $0 })
        }
        guard let waiters else { return }
        let (waiting, answers, cancelWaiters) = (waiters.waiting, waiters.answers, waiters.cancels)
        pipe.end()
        for continuation in waiting { continuation.resume(returning: exit) }
        for continuation in answers { continuation.resume(returning: nil) }
        for continuation in cancelWaiters { continuation.resume() }
    }

    // A line on its standard output.
    public func write(_ line: String) {
        pipe.deliver(Data(line.utf8))
    }

    public func update(_ session: String, _ update: String) {
        guard let value = Self.value(update) else { preconditionFailure("A test's update is JSON.") }
        send(["jsonrpc": "2.0", "method": "session/update", "params": ["sessionId": session, "update": value]])
    }

    func send(_ object: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return }
        pipe.deliver(data)
    }

    func isCancelled(_ session: String) -> Bool {
        state.withLock { $0.cancelled.contains(session) }
    }

    func waitForCancel(_ session: String) async {
        await withCheckedContinuation { continuation in
            let now = state.withLock { state -> Bool in
                if state.cancelled.contains(session) || state.exit != nil { return true }
                state.cancelWaiters[session, default: []].append(continuation)
                return false
            }
            if now { continuation.resume() }
        }
    }

    func ask(_ session: String, toolCall: String, options: String) async -> String? {
        let id = state.withLock { state in
            state.nextQuestion += 1
            return "question-\(state.nextQuestion)"
        }
        return await withCheckedContinuation { continuation in
            let ended = state.withLock { state -> Bool in
                if state.exit != nil { return true }
                state.answers[id] = continuation
                return false
            }
            if ended {
                continuation.resume(returning: nil)
                return
            }
            send([
                "jsonrpc": "2.0", "id": id, "method": "session/request_permission",
                "params": [
                    "sessionId": session, "toolCall": Self.value(toolCall) ?? [:], "options": Self.value(options) ?? [],
                ],
            ])
        }
    }

    public func withdraw(_ question: String) {
        send(["jsonrpc": "2.0", "method": "$/cancel_request", "params": ["requestId": question]])
    }

    func received(_ line: Data) {
        state.withLock { $0.received.append(line) }
        guard let message = Self.object(line) else { return }
        let id = message["id"]
        if let method = message["method"] as? String {
            handle(method, params: message["params"] as? [String: Any] ?? [:], id: id)
        } else if let id = id as? String {
            let outcome = (message["result"] as? [String: Any])?["outcome"] as? [String: Any]
            let answer = state.withLock { $0.answers.removeValue(forKey: id) }
            answer?.resume(
                returning: outcome?["outcome"] as? String == "selected" ? outcome?["optionId"] as? String : nil)
        }
    }

    func inputEnded() {
        exit(LocalAgentExit(status: 0))
    }

    private func handle(_ method: String, params: [String: Any], id: Any?) {
        let options = agent.options
        switch method {
        case "initialize":
            reply(
                id,
                result: [
                    "protocolVersion": options.protocolVersion,
                    "agentCapabilities": Self.value(options.capabilities) ?? [:],
                    "agentInfo": ["name": "fake-agent", "title": "Fake Agent", "version": "1.0.0"],
                    "authMethods": Self.value(options.authMethods) ?? [],
                ])
        case "session/new":
            if let failure = options.newSessionError {
                send([
                    "jsonrpc": "2.0", "id": id ?? NSNull(),
                    "error": ["code": failure.code, "message": failure.message],
                ])
            } else {
                reply(id, result: ["sessionId": options.session])
            }
        case "session/load":
            let session = params["sessionId"] as? String ?? ""
            for update in options.history {
                self.update(session, update)
            }
            reply(id, result: [:])
        case "session/resume":
            reply(id, result: [:])
        case "session/list":
            reply(id, result: ["sessions": Self.value(options.listed) ?? []])
        case "session/prompt":
            let session = params["sessionId"] as? String ?? ""
            _ = state.withLock { $0.cancelled.remove(session) }
            let turn = agent.turn
            let reply = Reply(id: id)
            Task {
                let reason = await turn(FakeACPTurn(process: self, session: session))
                self.reply(reply.id, result: ["stopReason": reason])
            }
        case "session/cancel":
            let session = params["sessionId"] as? String ?? ""
            let waiters = state.withLock { state in
                state.cancelled.insert(session)
                return state.cancelWaiters.removeValue(forKey: session) ?? []
            }
            for waiter in waiters { waiter.resume() }
        default:
            if id != nil {
                send([
                    "jsonrpc": "2.0", "id": id ?? NSNull(), "error": ["code": -32601, "message": "Method not found"],
                ])
            }
        }
    }

    // A number or a string from JSONSerialization, which the reply only writes back.
    private struct Reply: @unchecked Sendable {
        let id: Any?
    }

    private func reply(_ id: Any?, result: [String: Any]) {
        send(["jsonrpc": "2.0", "id": id ?? NSNull(), "result": result])
    }

    static func object(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    static func value(_ json: String) -> Any? {
        try? JSONSerialization.jsonObject(with: Data(json.utf8), options: [.fragmentsAllowed])
    }
}

// What a turn of the fake agent can do.
public struct FakeACPTurn: Sendable {
    public let process: FakeACPProcess
    public let session: String

    public func update(_ update: String) {
        process.update(session, update)
    }

    // The option the client chose, or nil for cancelled.
    public func ask(toolCall: String, options: String) async -> String? {
        await process.ask(session, toolCall: toolCall, options: options)
    }

    public var isCancelled: Bool { process.isCancelled(session) }

    public func waitForCancel() async {
        await process.waitForCancel(session)
    }
}

final class FakeACPChannel: LineChannel, @unchecked Sendable {
    // Set once, before the channel is handed out.
    weak var process: FakeACPProcess?
    let lines: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    private let closed = Mutex(false)

    init() {
        (lines, continuation) = AsyncStream.makeStream(bufferingPolicy: .unbounded)
    }

    func deliver(_ line: Data) {
        continuation.yield(line)
    }

    func end() {
        continuation.finish()
    }

    func send(_ line: Data) async -> Bool {
        guard !closed.withLock({ $0 }), let process else { return false }
        process.received(line)
        return true
    }

    func finishWriting() {
        process?.inputEnded()
    }

    func close() {
        closed.withLock { $0 = true }
        continuation.finish()
    }
}
