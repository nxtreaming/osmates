import Foundation
import OSMatesDomain
import Synchronization
import Testing

@testable import OSMatesMCP

// A toolbox whose `echo` meets the next build while `handsOver` is set, and whose `slow` waits to be let go.
final class HandoffToolbox: MCPToolbox {
    private struct State {
        var handsOver = false
        var slowHeld = true
        var subscribers: [AsyncStream<String>.Continuation] = []
    }

    private let state = Mutex(State())

    init(handsOver: Bool = false) {
        state.withLock { $0.handsOver = handsOver }
    }

    func handOver(_ value: Bool) {
        state.withLock { $0.handsOver = value }
    }

    func releaseSlow() {
        state.withLock { $0.slowHeld = false }
    }

    func change(_ uri: String) {
        for subscriber in state.withLock({ $0.subscribers }) {
            subscriber.yield(uri)
        }
    }

    let tools = ["echo", "slow"].map {
        MCPTool(name: $0, title: $0, description: $0, inputSchema: ["type": "object"], annotations: [:])
    }

    func call(_ name: String, arguments: [String: JSONValue], context: MCPCallContext) async -> MCPToolOutcome {
        if name == "slow" {
            while state.withLock({ $0.slowHeld }) {
                try? await Task.sleep(for: .milliseconds(5))
            }
            return .result(MCPToolResult(content: [.text("slow done")]))
        }
        if state.withLock({ $0.handsOver }) {
            return .handOver
        }
        return .result(MCPToolResult(content: [.text("echo \(arguments["n"]?.intValue ?? 0)")]))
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
        let (stream, continuation) = AsyncStream.makeStream(of: String.self)
        state.withLock { $0.subscribers.append(continuation) }
        return stream
    }

    func cacheScope(of result: MCPCacheable) -> MCPCacheScope { .public }
}

// ADR-0093 point 15: `osmates mcp` of the earlier build hands its session to the next build's server, which replays
// the client's own lines and answers what the earlier one refused, and nothing twice.
@Suite(.timeLimit(.minutes(1))) struct MCPServerHandoffTests {
    func server(_ toolbox: HandoffToolbox, _ client: Client) -> MCPServer {
        MCPServer(
            toolbox: toolbox, name: "osmates", version: "0.2.0", instructions: "Test server.",
            send: { await client.send($0) })
    }

    static func handedOver(_ server: MCPServer) async -> MCPHandoff {
        await server.waitForHandoff()
        return await server.takeHandoff()
    }

    static func line(_ message: JSONValue) throws -> Data {
        try JSONEncoder().encode(message)
    }

    static func request(_ id: Int, _ method: String, _ params: JSONValue) -> JSONValue {
        ["jsonrpc": "2.0", "id": .number(Double(id)), "method": .string(method), "params": params]
    }

    static func initialize(_ version: String) throws -> Data {
        try line(
            request(
                1, "initialize",
                ["protocolVersion": .string(version), "capabilities": [:], "clientInfo": ["name": "c"]]))
    }

    static func echo(_ id: Int) throws -> Data {
        try line(request(id, "tools/call", ["name": "echo", "arguments": ["n": .number(Double(id))]]))
    }

    static let initialized = Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8)

    @Test func handsOverBetweenMessagesAndReplaysTheRefusedCall() async throws {
        let toolbox = HandoffToolbox(handsOver: true)
        let before = Client()
        let earlier = server(toolbox, before)
        await earlier.receive(try Self.initialize("2025-06-18"))
        await earlier.receive(Self.initialized)
        _ = try await before.response(to: 1)
        await earlier.receive(try Self.echo(2))

        let handoff = await Self.handedOver(earlier)

        #expect(handoff.answered == [.number(1)])
        #expect(handoff.lines.count == 3 && handoff.unread.isEmpty)
        #expect(await before.sent.count == 1, "the refused call is not answered here")
        let after = Client()
        let next = server(HandoffToolbox(), after)
        await next.resume(handoff)
        let answer = try await after.response(to: 2)
        #expect(answer["result"]?["content"]?.arrayValue?.first?["text"] == "echo 2")
        try await Task.sleep(for: .milliseconds(50))
        #expect(await after.sent.count == 1, "initialize is not answered twice")
    }

    @Test func replaysInitializeAtTheAgreedVersionAndAnswersNothingTwice() async throws {
        let before = Client()
        let earlier = server(HandoffToolbox(handsOver: true), before)
        await earlier.receive(try Self.initialize("2099-01-01"))
        let agreed = try await before.response(to: 1)["result"]?["protocolVersion"]?.stringValue
        await earlier.receive(try Self.echo(2))

        let handoff = await Self.handedOver(earlier)
        let replayed = try JSONDecoder().decode(JSONValue.self, from: Data(try #require(handoff.lines.first).utf8))

        #expect(agreed == "2025-11-25")
        #expect(replayed["params"]?["protocolVersion"]?.stringValue == agreed)
    }

    @Test func keepsSubscriptionsAndLogLevel() async throws {
        let before = Client()
        let earlier = server(HandoffToolbox(handsOver: true), before)
        await earlier.receive(try Self.initialize("2025-11-25"))
        await earlier.receive(try Self.line(Self.request(3, "resources/subscribe", ["uri": "osmates://machine/a"])))
        await earlier.receive(try Self.line(Self.request(4, "resources/subscribe", ["uri": "osmates://machine/b"])))
        await earlier.receive(try Self.line(Self.request(5, "resources/unsubscribe", ["uri": "osmates://machine/b"])))
        await earlier.receive(try Self.line(Self.request(6, "logging/setLevel", ["level": "info"])))
        _ = try await before.response(to: 6)
        await earlier.receive(try Self.echo(7))

        let handoff = await Self.handedOver(earlier)

        #expect(Set(handoff.answered) == [.number(1), .number(3), .number(6)])
        #expect(!handoff.lines.contains { $0.contains("machine/b") })
        let after = Client()
        let toolbox = HandoffToolbox()
        let next = server(toolbox, after)
        await next.resume(handoff)
        _ = try await after.response(to: 7)
        try await Task.sleep(for: .milliseconds(50))
        toolbox.change("osmates://machine/a")
        let deadline = ContinuousClock.now + .seconds(5)
        while await after.notifications("notifications/resources/updated").isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await after.notifications("notifications/resources/updated").count == 1)
        #expect(await after.sent.filter { $0["id"] != nil }.map { $0["id"] } == [.number(7)])
    }

    @Test func aModernClientNeedsOnlyItsRefusedCalls() async throws {
        let before = Client()
        let earlier = server(HandoffToolbox(handsOver: true), before)
        let meta: JSONValue = [
            "io.modelcontextprotocol/protocolVersion": "2026-07-28", "io.modelcontextprotocol/clientCapabilities": [:],
        ]
        await earlier.receive(
            try Self.line(Self.request(9, "tools/call", ["name": "echo", "arguments": ["n": 9], "_meta": meta])))

        let handoff = await Self.handedOver(earlier)

        #expect(handoff.lines.count == 1 && handoff.answered.isEmpty)
    }

    @Test func letsRunningCallsEndFirst() async throws {
        let toolbox = HandoffToolbox(handsOver: true)
        let before = Client()
        let earlier = server(toolbox, before)
        await earlier.receive(try Self.initialize("2025-11-25"))
        await earlier.receive(try Self.line(Self.request(2, "tools/call", ["name": "slow"])))
        await earlier.receive(try Self.echo(3))
        let ready = Mutex(false)
        let handing = Task {
            let handoff = await Self.handedOver(earlier)
            ready.withLock { $0 = true }
            return handoff
        }
        try await Task.sleep(for: .milliseconds(100))
        #expect(!ready.withLock { $0 }, "the slow call still runs")
        await earlier.receive(try Self.echo(4))

        toolbox.releaseSlow()
        let handoff = await handing.value

        #expect(try await before.response(to: 2)["result"]?["content"]?.arrayValue?.first?["text"] == "slow done")
        #expect(String(decoding: handoff.unread, as: UTF8.self).contains(#""id":4"#), "a line that came after")
    }

    @Test func handsOverOnce() async throws {
        let after = Client()
        let resumed = server(HandoffToolbox(handsOver: true), after)
        await resumed.resume(MCPHandoff(lines: [], answered: [], unread: Data()))
        await resumed.receive(try Self.initialize("2025-11-25"))
        await resumed.receive(try Self.echo(2))

        let answer = try await after.response(to: 2)

        #expect(answer["result"]?["isError"] == true)
        #expect(
            answer["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue?.contains(
                "Restart the client's OSMates server.") == true)
        #expect(answer["result"]?["structuredContent"]?["error"]?["code"] == "otherBuild")
    }

    @Test func answersTheCapturedCallsWhenExecFailsOrTheVersionIsGone() async throws {
        let before = Client()
        let earlier = server(HandoffToolbox(handsOver: true), before)
        await earlier.receive(try Self.initialize("2025-11-25"))
        await earlier.receive(try Self.echo(2))
        await earlier.waitForHandoff()

        await earlier.abandonHandoff(because: "The session could not go to the updated OSMates: ENOENT.")
        let refused = try await before.response(to: 2)
        #expect(refused["error"]?["message"]?.stringValue?.contains("ENOENT") == true)

        let after = Client()
        let next = server(HandoffToolbox(), after)
        let gone = String(decoding: try Self.initialize("2024-01-01"), as: UTF8.self)
        await next.resume(
            MCPHandoff(
                lines: [gone, String(decoding: try Self.echo(5), as: UTF8.self)], answered: [.number(1)], unread: Data()
            ))
        let answer = try await after.response(to: 5)
        #expect(answer["error"]?["message"]?.stringValue?.contains("2024-01-01") == true)
    }

    // UpdateBootstrapTests compare its keys with the bootstrap's fixture.
    @Test func theHandoffFileReadsBackAsWritten() throws {
        let handoff = MCPHandoff(lines: ["{}"], answered: [.number(1)], unread: Data("x".utf8))

        #expect(try MCPHandoff.decode(handoff.encoded()) == handoff)
    }
}

// ADR-0093 point 15: what the process read and did not handle goes whole to the next one.
@Suite(.timeLimit(.minutes(1))) struct StdioTransportTests {
    @Test func unreadInputSurvivesAHandoff() async throws {
        let pipe = Pipe()
        let input = LineInput(descriptor: pipe.fileHandleForReading.fileDescriptor, unread: Data("first\n".utf8))
        try pipe.fileHandleForWriting.write(contentsOf: Data("second\nthird\npart".utf8))
        input.start()
        try await Task.sleep(for: .milliseconds(100))

        #expect(await input.next() == .line(Data("first".utf8)))
        #expect(await input.next() == .line(Data("second".utf8)))
        input.stopForHandoff()
        #expect(await input.next() == .handoff, "before the lines it read")
        let unread = input.takeUnread()

        #expect(String(decoding: unread, as: UTF8.self) == "third\npart")
        input.start(unread: unread)
        #expect(await input.next() == .line(Data("third".utf8)))
        try pipe.fileHandleForWriting.close()
        #expect(await input.next() == .line(Data("part".utf8)))
        #expect(await input.next() == nil)
    }

    // The reader waits for a line when the handoff is asked for, as the transport's loop does.
    @Test func aWaitingReaderIsToldOfTheHandoff() async throws {
        let pipe = Pipe()
        let input = LineInput(descriptor: pipe.fileHandleForReading.fileDescriptor)
        input.start()
        let waiting = Task { await input.next() }
        try await Task.sleep(for: .milliseconds(50))

        input.stopForHandoff()

        #expect(await waiting.value == .handoff)
        try pipe.fileHandleForWriting.write(contentsOf: Data("later\n".utf8))
        input.start(unread: input.takeUnread())
        #expect(await input.next() == .line(Data("later".utf8)))
        try pipe.fileHandleForWriting.close()
    }

    // A reader released with input on its pipe and nobody at next(): the source's event, held on the queue until the
    // reader is gone, reads nothing and does not reach it.
    @Test func aReleasedReaderLeavesItsQueuedEventUnread() throws {
        let pipe = Pipe()
        let descriptor = pipe.fileHandleForReading.fileDescriptor
        var input: LineInput? = LineInput(descriptor: descriptor)
        input?.start()
        let queue = try #require(input?.queue)
        queue.suspend()
        try pipe.fileHandleForWriting.write(contentsOf: Data("pending\n".utf8))
        weak let released = input

        input = nil
        queue.resume()
        queue.sync {}

        #expect(released == nil)
        _ = fcntl(descriptor, F_SETFL, O_NONBLOCK)
        var bytes = [UInt8](repeating: 0, count: 16)
        let count = read(descriptor, &bytes, bytes.count)
        #expect(Data(bytes.prefix(max(count, 0))) == Data("pending\n".utf8))
    }
}
