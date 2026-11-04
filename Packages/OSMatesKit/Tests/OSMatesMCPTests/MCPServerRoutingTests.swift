import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesMCP
import OSMatesTesting
import Synchronization
import Testing

// Stdio writes both to one stream; HTTP needs each message's exchange (ADR-0150 point 5).
@Suite(.timeLimit(.minutes(1))) struct MCPServerRoutingTests {
    final class Routed: Sendable {
        let messages = Mutex<[(JSONValue, MCPRoute)]>([])

        func record(_ message: JSONValue, _ route: MCPRoute) {
            messages.withLock { $0.append((message, route)) }
        }

        func routes(where body: (JSONValue) -> Bool) -> [MCPRoute] {
            messages.withLock { $0.filter { body($0.0) }.map(\.1) }
        }

        func waitFor(_ count: Int) async throws {
            let deadline = ContinuousClock.now + .seconds(10)
            while messages.withLock({ $0.count }) < count, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
        }
    }

    let harness = Harness()
    let routed = Routed()
    let changes = ResourceChanges()

    // The harness's tools, which report progress before each result and change the resources a test names.
    func server() -> MCPServer {
        let routed = routed
        return MCPServer(
            toolbox: ScriptedToolbox(
                base: VirtualMachineToolbox(
                    service: harness.supervisor, jobs: harness.jobs, recognizer: FakeTextRecognizer(),
                    openFile: Harness.openFile, openSource: { HandedSource(try Harness.openFile($0)) }),
                progress: true, changes: changes),
            name: "osmates", version: "1.0", instructions: "Test server.", routing: { routed.record($0, $1) })
    }

    static func line(_ message: JSONValue) throws -> Data {
        try JSONEncoder().encode(message)
    }

    static func call(_ id: JSONValue, progress token: String) -> JSONValue {
        [
            "jsonrpc": "2.0", "id": id, "method": "tools/call",
            "params": [
                "name": "vm_list", "arguments": [:],
                "_meta": [
                    "io.modelcontextprotocol/protocolVersion": "2026-07-28",
                    "io.modelcontextprotocol/clientCapabilities": [:], "progressToken": .string(token),
                ],
            ],
        ]
    }

    func eventually(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(condition())
    }

    // Two calls in flight at once: each one's progress and response go to that call, and nothing to the session.
    @Test func responsesAndProgressGoToTheirRequest() async throws {
        let server = server()
        await server.receive(
            try Self.line([
                "jsonrpc": "2.0", "id": "a", "method": "tools/list", "params": ["_meta": Harness.modernMeta],
            ]))
        async let seven: Void = server.receive(try Self.line(Self.call(7, progress: "p7")))
        async let eight: Void = server.receive(try Self.line(Self.call(8, progress: "p8")))
        _ = try await (seven, eight)
        try await routed.waitFor(7)
        #expect(routed.routes { $0["id"] == "a" } == [.request("a")])
        #expect(routed.routes { $0["id"] == 7 } == [.request(7)])
        #expect(routed.routes { $0["id"] == 8 } == [.request(8)])
        #expect(routed.routes { $0["params"]?["progressToken"] == "p7" } == [.request(7), .request(7)])
        #expect(routed.routes { $0["params"]?["progressToken"] == "p8" } == [.request(8), .request(8)])
        #expect(routed.routes { _ in true }.allSatisfy { $0 != .session })

        await server.receive(Data("{".utf8))
        try await routed.waitFor(8)
        #expect(routed.routes { $0["error"]?["code"] == -32700 } == [.session])
    }

    @Test func listenNotificationsGoToTheListenRequest() async throws {
        let server = server()
        await server.receive(
            try Self.line([
                "jsonrpc": "2.0", "id": 9, "method": "subscriptions/listen",
                "params": [
                    "_meta": Harness.modernMeta,
                    "notifications": ["resourceSubscriptions": ["osmates://machines"]],
                ],
            ]))
        try await routed.waitFor(1)
        try await eventually { changes.listeners == 1 }
        changes.change("osmates://machines")
        try await routed.waitFor(2)
        let acknowledged = routed.routes { $0["method"] == "notifications/subscriptions/acknowledged" }
        let updated = routed.messages.withLock { $0.filter { $0.0["method"] == "notifications/resources/updated" } }
        #expect(acknowledged == [.request(9)])
        #expect(updated.map(\.1) == [.request(9)])
        #expect(updated.first?.0["params"]?["_meta"]?[MCPServer.subscriptionKey] == 9)
        #expect(updated.first?.0["params"]?["uri"] == "osmates://machines")
        await server.finish()

        let older = self.server()
        let before = routed.messages.withLock { $0.count }
        await older.receive(
            try Self.line([
                "jsonrpc": "2.0", "id": 1, "method": "initialize",
                "params": ["protocolVersion": "2025-06-18", "capabilities": [:]],
            ]))
        await older.receive(try Self.line(["jsonrpc": "2.0", "method": "notifications/initialized"]))
        await older.receive(
            try Self.line([
                "jsonrpc": "2.0", "id": 2, "method": "resources/subscribe", "params": ["uri": "osmates://machines"],
            ]))
        try await routed.waitFor(before + 2)
        try await eventually { changes.listeners == 2 }
        changes.change("osmates://machines")
        try await routed.waitFor(before + 3)
        let olderUpdates = routed.messages.withLock {
            $0.dropFirst(before).filter { $0.0["method"] == "notifications/resources/updated" }
        }
        #expect(olderUpdates.map(\.1) == [.session])
        await older.finish()
    }

    // `send:` is `routing:` without the route: stdio gets the same messages in one stream.
    @Test func stdioOutputUnchanged() async throws {
        let lines = Locked<[JSONValue]>([])
        let stdio = MCPServer(
            toolbox: VirtualMachineToolbox(
                service: harness.supervisor, jobs: harness.jobs, recognizer: FakeTextRecognizer(),
                openFile: Harness.openFile, openSource: { HandedSource(try Harness.openFile($0)) }),
            name: "osmates", version: "1.0", instructions: "Test server.",
            send: { message in lines.withLock { $0.append(message) } })
        let routing = server()
        let request = try Self.line([
            "jsonrpc": "2.0", "id": 1, "method": "tools/list", "params": ["_meta": Harness.modernMeta],
        ])
        await stdio.receive(request)
        await routing.receive(request)
        try await routed.waitFor(1)
        let deadline = ContinuousClock.now + .seconds(10)
        while lines.withLock({ $0.isEmpty }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(lines.withLock { $0 } == routed.messages.withLock { $0.map(\.0) })
    }
}
