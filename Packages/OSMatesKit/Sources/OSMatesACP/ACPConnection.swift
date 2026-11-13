import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesMCP
import os

// The client's end of ACP over an agent's standard input and output: JSON-RPC 2.0, a message a line
// (https://agentclientprotocol.com/protocol/v1/transports.md). The agent's requests other than permission questions
// get "method not found": the client offers no file system or terminal of its own.
public final class ACPConnection: LocalAgentConnection {
    public static let setupLimit = Duration.seconds(120)
    public static let listLimit = Duration.seconds(30)
    // Pages of `session/list` read at most.
    public static let maximumPages = 10

    public let info: LocalAgentInfo
    public let events: AsyncStream<LocalAgentEvent>
    private let wire: Wire

    init(wire: Wire, info: LocalAgentInfo) {
        self.wire = wire
        self.info = info
        events = wire.events
    }

    // Starts reading the agent and initializes it, or ends the process and throws why.
    static func open(_ process: any LocalAgentProcess, clientVersion: String) async throws -> ACPConnection {
        let wire = Wire(process: process)
        await wire.start()
        do {
            let result = try await wire.request(
                "initialize", ACPMessages.initialize(clientVersion: clientVersion), within: setupLimit)
            return ACPConnection(wire: wire, info: try ACPMessages.info(result))
        } catch {
            await wire.close()
            throw error
        }
    }

    public func newSession(in folder: String, servers: [LocalAgentServer]) async throws -> LocalAgentSessionID {
        let result = try await wire.request(
            "session/new", ACPMessages.session(nil, folder: folder, servers: servers), within: Self.setupLimit)
        guard let id = result["sessionId"]?.stringValue else {
            throw LocalAgentFailure.unexpectedReply(method: "session/new")
        }
        return LocalAgentSessionID(id)
    }

    public func load(_ session: LocalAgentSessionID, in folder: String, servers: [LocalAgentServer]) async throws {
        guard info.canLoadSessions else { throw LocalAgentFailure.unsupported(method: "session/load") }
        _ = try await wire.request(
            "session/load", ACPMessages.session(session, folder: folder, servers: servers), within: Self.setupLimit)
    }

    public func resume(_ session: LocalAgentSessionID, in folder: String, servers: [LocalAgentServer]) async throws {
        guard info.canResumeSessions else { throw LocalAgentFailure.unsupported(method: "session/resume") }
        _ = try await wire.request(
            "session/resume", ACPMessages.session(session, folder: folder, servers: servers), within: Self.setupLimit)
    }

    public func sessions(in folder: String?) async throws -> [LocalAgentSessionSummary] {
        guard info.canListSessions else { throw LocalAgentFailure.unsupported(method: "session/list") }
        var sessions: [LocalAgentSessionSummary] = []
        var cursor: String?
        for _ in 0..<Self.maximumPages {
            var params: [String: JSONValue] = [:]
            if let folder { params["cwd"] = .string(folder) }
            if let cursor { params["cursor"] = .string(cursor) }
            let page = ACPMessages.summaries(
                try await wire.request("session/list", .object(params), within: Self.listLimit))
            sessions += page.sessions
            guard let next = page.next, next != cursor else { break }
            cursor = next
        }
        return sessions
    }

    public func prompt(_ prompt: LocalAgentPrompt, in session: LocalAgentSessionID) async throws
        -> LocalAgentStopReason
    {
        guard await wire.beginTurn(session) else { throw LocalAgentFailure.busy }
        let result: JSONValue
        do {
            result = try await wire.request("session/prompt", ACPMessages.prompt(prompt, in: session), within: nil)
        } catch Wire.Cancelled.request {
            await wire.endTurn(session)
            return .cancelled
        } catch {
            await wire.endTurn(session)
            throw error
        }
        await wire.endTurn(session)
        guard let reason = result["stopReason"]?.stringValue else {
            throw LocalAgentFailure.unexpectedReply(method: "session/prompt")
        }
        return LocalAgentStopReason(reason)
    }

    public func cancel(_ session: LocalAgentSessionID) async {
        await wire.cancel(session)
    }

    public func answer(_ permission: Int, with option: String?) async {
        await wire.answer(permission, with: option)
    }

    public func close() async {
        await wire.close()
    }
}

extension ACPConnection {
    actor Wire {
        enum Cancelled: Error {
            // The agent answered -32800.
            case request
        }

        private enum Pending {
            case sent(method: String)
            case waiting(method: String, CheckedContinuation<JSONValue, any Error>)
            case answered(Result<JSONValue, any Error>)
        }

        private struct Question {
            var agentID: JSONValue
            var session: LocalAgentSessionID
        }

        nonisolated let events: AsyncStream<LocalAgentEvent>
        private let continuation: AsyncStream<LocalAgentEvent>.Continuation
        private let process: any LocalAgentProcess
        private let log = Logger(subsystem: "com.osmates.OSMates", category: "local-agent")
        private var nextID = 0
        private var nextQuestion = 1
        private var pending: [Int: Pending] = [:]
        private var questions: [Int: Question] = [:]
        private var turns: Set<LocalAgentSessionID> = []
        private var ended: LocalAgentExit?

        init(process: any LocalAgentProcess) {
            self.process = process
            (events, continuation) = AsyncStream.makeStream(bufferingPolicy: .unbounded)
        }

        // A program the agent started may hold its output open after it ended, so a second after its end the
        // channel closes, and the lines read before it still come.
        func start() {
            Task { await read() }
            let process = process
            Task {
                _ = await process.exited()
                try? await Task.sleep(for: .seconds(1))
                process.channel.close()
            }
        }

        func request(_ method: String, _ params: JSONValue, within limit: Duration?) async throws -> JSONValue {
            if let ended { throw LocalAgentFailure.quit(ended) }
            let id = nextID
            nextID += 1
            pending[id] = .sent(method: method)
            let message: JSONValue = [
                "jsonrpc": "2.0", "id": .number(Double(id)), "method": .string(method), "params": params,
            ]
            guard await send(message) else {
                pending[id] = nil
                throw LocalAgentFailure.quit(ended ?? LocalAgentExit())
            }
            let timer = limit.map { limit in
                Task { [weak self] in
                    guard (try? await Task.sleep(for: limit)) != nil else { return }
                    await self?.settle(id, with: .failure(LocalAgentFailure.noAnswer(method: method)))
                }
            }
            defer { timer?.cancel() }
            return try await withCheckedThrowingContinuation { continuation in
                switch pending[id] {
                case .answered(let result):
                    pending[id] = nil
                    continuation.resume(with: result)
                case .sent(let method):
                    pending[id] = .waiting(method: method, continuation)
                case .waiting, nil:
                    continuation.resume(throwing: LocalAgentFailure.quit(ended ?? LocalAgentExit()))
                }
            }
        }

        func beginTurn(_ session: LocalAgentSessionID) -> Bool {
            turns.insert(session).inserted
        }

        func endTurn(_ session: LocalAgentSessionID) {
            turns.remove(session)
        }

        // https://agentclientprotocol.com/protocol/v1/prompt-turn.md#cancellation
        func cancel(_ session: LocalAgentSessionID) async {
            guard ended == nil else { return }
            _ = await send([
                "jsonrpc": "2.0", "method": "session/cancel", "params": ["sessionId": .string(session.rawValue)],
            ])
            for (id, question) in questions where question.session == session {
                await answer(id, with: nil)
                continuation.yield(.permissionWithdrawn(id))
            }
        }

        func answer(_ question: Int, with option: String?) async {
            guard let open = questions.removeValue(forKey: question) else { return }
            _ = await send(JSONRPCMessage.result(ACPMessages.outcome(option), id: open.agentID))
        }

        // Closing its input ends a well-behaved agent; one still running 2 seconds later is ended.
        func close() async {
            process.channel.finishWriting()
            let process = process
            let ending = Task {
                try await Task.sleep(for: .seconds(2))
                process.terminate()
            }
            let exit = await process.exited()
            ending.cancel()
            process.channel.close()
            finish(exit)
        }

        private func send(_ message: JSONValue) async -> Bool {
            guard ended == nil, let line = StdioTransport.encoded(message) else { return false }
            return await process.channel.send(line)
        }

        private func settle(_ id: Int, with result: Result<JSONValue, any Error>) {
            switch pending[id] {
            case .waiting(_, let continuation):
                pending[id] = nil
                continuation.resume(with: result)
            case .sent:
                pending[id] = .answered(result)
            case .answered, nil:
                break
            }
        }

        private func read() async {
            for await line in process.channel.lines {
                receive(line)
            }
            await finish(process.exited())
        }

        private func finish(_ exit: LocalAgentExit) {
            guard ended == nil else { return }
            ended = exit
            for id in pending.keys {
                settle(id, with: .failure(LocalAgentFailure.quit(exit)))
            }
            pending = [:]
            questions = [:]
            continuation.yield(.exited(exit))
            continuation.finish()
        }

        private func receive(_ line: Data) {
            let message: JSONRPCMessage
            do {
                message = try JSONRPCMessage(parsing: line)
            } catch {
                log.error("The agent wrote a line that is not JSON-RPC: \(error.message, privacy: .public)")
                return
            }
            if message.isResponse, let id = message.id?.intValue {
                settle(id, with: response(message))
            } else if let method = message.method, let id = message.id {
                request(method, message.params, id: id)
            } else if let method = message.method {
                notification(method, message.params)
            }
        }

        private func response(_ message: JSONRPCMessage) -> Result<JSONValue, any Error> {
            guard let error = message.error else { return .success(message.result ?? .null) }
            switch error["code"]?.intValue {
            case -32000: return .failure(LocalAgentFailure.needsSignIn)
            case -32800: return .failure(Cancelled.request)
            default:
                let text = error["message"]?.stringValue ?? ""
                return .failure(LocalAgentFailure.refused(GuestText.inlineEscaped(text)))
            }
        }

        private func request(_ method: String, _ params: JSONValue?, id: JSONValue) {
            guard method == "session/request_permission" else {
                let refusal = JSONRPCError(code: JSONRPCError.methodNotFound, message: "Method not found")
                Task { _ = await send(JSONRPCMessage.error(refusal, id: id)) }
                return
            }
            let local = nextQuestion
            nextQuestion += 1
            guard let params, let permission = ACPMessages.permission(params, id: local) else {
                let refusal = JSONRPCError(code: JSONRPCError.invalidParams, message: "Invalid params")
                Task { _ = await send(JSONRPCMessage.error(refusal, id: id)) }
                return
            }
            questions[local] = Question(agentID: id, session: permission.session)
            continuation.yield(.permission(permission))
        }

        private func notification(_ method: String, _ params: JSONValue?) {
            switch method {
            case "session/update":
                guard let session = params?["sessionId"]?.stringValue, let value = params?["update"],
                    let update = ACPMessages.update(value)
                else { return }
                continuation.yield(.update(LocalAgentSessionID(session), update))
            case "$/cancel_request":
                // https://agentclientprotocol.com/protocol/v1/cancellation.md
                guard let target = params?["requestId"],
                    let question = questions.first(where: { $0.value.agentID == target })?.key
                else { return }
                Task {
                    await answer(question, with: nil)
                    continuation.yield(.permissionWithdrawn(question))
                }
            default:
                break
            }
        }
    }
}

// Starts the person's agent and initializes ACP with it (ADR-0200).
public struct ACPLocalAgents: LocalAgents {
    private let launcher: any LocalAgentLauncher
    private let clientVersion: String

    public init(launcher: any LocalAgentLauncher, clientVersion: String) {
        self.launcher = launcher
        self.clientVersion = clientVersion
    }

    public func connect(_ program: LocalAgentProgram, in folder: String) async throws -> any LocalAgentConnection {
        try await ACPConnection.open(launcher.start(program, in: folder), clientVersion: clientVersion)
    }
}
