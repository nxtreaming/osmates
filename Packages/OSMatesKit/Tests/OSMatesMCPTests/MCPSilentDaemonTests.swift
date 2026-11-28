import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesMCP

// Each test races its own deadline, as a wait that ignores cancellation outlives the suite's time limit.
@Suite(.timeLimit(.minutes(1))) struct MCPSilentDaemonTests {
    static let limits = MCPServer.Limits(instructions: .milliseconds(100), finish: .seconds(2))

    @Test func discoverAnswersWithinTheLimitWithoutTheEdition() async throws {
        let daemon = SilentDaemon()
        defer { daemon.end() }
        let harness = Harness(
            instructions: VirtualMachineToolbox.instructions, edition: daemon, policy: daemon, limits: Self.limits)
        let started = ContinuousClock.now

        let discovered = try await harness.modern(1, "server/discover")["result"]?["instructions"]?.stringValue
        let initialized = try await harness.request(
            2, "initialize", ["protocolVersion": "2025-11-25", "capabilities": [:], "clientInfo": ["name": "test"]]
        )["result"]?["instructions"]?.stringValue

        #expect(ContinuousClock.now - started < .seconds(5))
        #expect(discovered == VirtualMachineToolbox.instructions)
        #expect(initialized == VirtualMachineToolbox.instructions)
        #expect(daemon.asked == 2, "the edition and the keys, read once a session")
    }

    @Test func finishAnswersACallOsmatesdNeverAnswers() async throws {
        let daemon = SilentDaemon()
        defer { daemon.end() }
        let client = Client()
        let server = MCPServer(
            toolbox: AskingToolbox(daemon), name: "osmates", version: "1.0", instructions: "Test server.",
            limits: Self.limits, send: { await client.send($0) })
        await server.receive(try JSONEncoder().encode(Self.call(7)))
        for _ in 0..<200 where daemon.asked == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        let started = ContinuousClock.now

        try await withDeadline(.seconds(10)) { await server.finish() }

        #expect(ContinuousClock.now - started < .seconds(5))
        let answer = try await client.response(to: 7)
        #expect(answer["error"]?["code"] == -32603)
        #expect(answer["error"]?["message"]?.stringValue?.contains("did not finish within 2 seconds") == true)
    }

    @Test func aCallWhoseAnswerIsOnItsWayGetsNoErrorAfterIt() async throws {
        let daemon = SilentDaemon()
        daemon.end()
        let client = Client()
        let writes = HeldWrites()
        let server = MCPServer(
            toolbox: AskingToolbox(daemon), name: "osmates", version: "1.0", instructions: "Test server.",
            limits: MCPServer.Limits(finish: .milliseconds(200)),
            send: { message in
                if message["result"] != nil { await writes.pass() }
                await client.send(message)
            })
        await server.receive(try JSONEncoder().encode(Self.call(7)))
        for _ in 0..<200 where writes.held == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(writes.held == 1)

        try await withDeadline(.seconds(10)) { await server.finish() }
        writes.release()

        let answer = try await client.response(to: 7)
        #expect(answer["result"] != nil, "\(answer)")
        let sent = await client.sent
        #expect(sent.filter { $0["id"] == 7 }.count == 1, "\(sent)")
    }

    @Test func theEndOfInputEndsServeWhileACallWaitsForOsmatesd() async throws {
        let daemon = SilentDaemon()
        defer { daemon.end() }
        let input = Pipe()
        try input.fileHandleForWriting.write(contentsOf: Self.lines([Self.discover(1), Self.call(2)]))
        try input.fileHandleForWriting.close()
        let output = try AnswerFile()
        let (reading, writing) = (input.fileHandleForReading, output.handle)
        let started = ContinuousClock.now

        try await withDeadline(.seconds(20)) {
            try await StdioTransport.serve(input: reading.fileDescriptor, output: writing) { send in
                MCPServer(
                    toolbox: AskingToolbox(daemon), name: "osmates", version: "1.0", instructions: "Test server.",
                    edition: daemon, policy: daemon, limits: Self.limits, send: send)
            }
        }

        #expect(ContinuousClock.now - started < .seconds(10))
        let answers = try output.answers()
        #expect(answers[1]?["result"]?["instructions"] == "Test server.", "\(answers)")
        #expect(answers[2]?["error"]?["code"] == -32603, "\(answers)")
    }

    static func discover(_ id: Int) -> JSONValue {
        [
            "jsonrpc": "2.0", "id": .number(Double(id)), "method": "server/discover",
            "params": ["_meta": Harness.modernMeta],
        ]
    }

    static func call(_ id: Int) -> JSONValue {
        [
            "jsonrpc": "2.0", "id": .number(Double(id)), "method": "tools/call",
            "params": ["name": "ask", "arguments": [:], "_meta": Harness.modernMeta],
        ]
    }

    static func lines(_ messages: [JSONValue]) throws -> Data {
        try messages.reduce(into: Data()) { $0 += try JSONEncoder().encode($1) + Data("\n".utf8) }
    }
}

// Holds the results the server writes, as an output nobody reads for a while does.
final class HeldWrites: Sendable {
    private let state = Mutex<(released: Bool, waiting: [CheckedContinuation<Void, Never>])>((false, []))

    var held: Int {
        state.withLock { $0.waiting.count }
    }

    func pass() async {
        await withCheckedContinuation { continuation in
            let released = state.withLock { state in
                if !state.released {
                    state.waiting.append(continuation)
                }
                return state.released
            }
            if released {
                continuation.resume()
            }
        }
    }

    func release() {
        let waiting = state.withLock { state in
            state.released = true
            defer { state.waiting = [] }
            return state.waiting
        }
        for continuation in waiting {
            continuation.resume()
        }
    }
}

// Not a pipe, so a server a failed test left running cannot end the test process with SIGPIPE.
final class AnswerFile: Sendable {
    let file = FileManager.default.temporaryDirectory.appending(path: "osmates-mcp-output-\(UUID().uuidString)")
    let handle: FileHandle

    init() throws {
        try Data().write(to: file)
        handle = try FileHandle(forWritingTo: file)
    }

    deinit {
        try? FileManager.default.removeItem(at: file)
    }

    func answers() throws -> [Int: JSONValue] {
        var answers: [Int: JSONValue] = [:]
        for line in try Data(contentsOf: file).split(separator: UInt8(ascii: "\n")) {
            let message = try JSONDecoder().decode(JSONValue.self, from: Data(line))
            if let id = message["id"]?.intValue {
                answers[id] = message
            }
        }
        return answers
    }
}

final class AskingToolbox: MCPToolbox {
    private let daemon: SilentDaemon

    init(_ daemon: SilentDaemon) {
        self.daemon = daemon
    }

    let tools = [
        MCPTool(name: "ask", title: "ask", description: "ask", inputSchema: ["type": "object"], annotations: [:])
    ]

    func call(_ name: String, arguments: [String: JSONValue], context: MCPCallContext) async -> MCPToolOutcome {
        do {
            let answer: String = try await daemon.reply()
            return .result(MCPToolResult(content: [.text(answer)]))
        } catch {
            return .result(.failure(Explanation(error)))
        }
    }

    func task(_ id: String) async -> MCPTask? { nil }
    func cancelTask(_ id: String) async -> MCPTask? { nil }
    func tasks() async -> [MCPTask] { [] }
    var resourceTemplates: [MCPResourceTemplate] { [] }
    func resources() async -> [MCPResource] { [] }

    func readResource(_ uri: String) async throws -> [MCPResourceContents] {
        throw MCPResourceNotFound(uri: uri)
    }

    func changes(of uris: [String]) -> AsyncStream<String> {
        AsyncStream { $0.finish() }
    }

    func cacheScope(of result: MCPCacheable) -> MCPCacheScope { .public }
}
