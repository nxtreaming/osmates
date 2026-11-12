import Foundation
import OSMatesApplication
import OSMatesContracts
import OSMatesDomain
import Testing
import XPC

@testable import OSMatesXPC

extension MessageEnvelopeTests {
    // A request names its sender's process, and inside an MCP request the tool and the call (ADR-0098 point 13).
    @Test func carriesTheToolCallAndTheProcess() throws {
        let tool = try #require(AuditToolCall(name: "vm_exec", call: "12"))
        let message = try MessageEnvelope.encode(
            DaemonRequest.status, build: MessageEnvelope.testBuild, process: 600, tool: tool)
        #expect(MessageEnvelope.tool(of: message) == tool)
        #expect(MessageEnvelope.process(of: message) == 600)

        let plain = try MessageEnvelope.encode(DaemonRequest.status)
        #expect(MessageEnvelope.tool(of: plain) == nil && MessageEnvelope.process(of: plain) == nil)

        var forged = try MessageEnvelope.encode(DaemonRequest.status)
        forged[MessageEnvelope.toolKey] = String(repeating: "a", count: 300) + "#1"
        #expect(MessageEnvelope.tool(of: forged) == nil)
        forged[MessageEnvelope.toolKey] = "vm exec#1"
        #expect(MessageEnvelope.tool(of: forged) == nil)
        forged[MessageEnvelope.toolKey] = "resources/read#a#b"
        #expect(MessageEnvelope.tool(of: forged) == AuditToolCall(name: "resources/read", call: "a#b"))
        forged[MessageEnvelope.processKey] = Int64(-1)
        #expect(MessageEnvelope.process(of: forged) == nil)
    }

    // A client's request takes the tool call `osmates mcp` answers from the task, and its own process.
    @Test func sendsTheTaskLocalToolCallWithARequest() throws {
        let tool = try #require(AuditToolCall(name: "vm_exec", call: "12"))
        let inside = try AuditContext.$tool.withValue(tool) {
            try MessageEnvelope.request(DaemonRequest.status, build: MessageEnvelope.testBuild)
        }
        #expect(MessageEnvelope.tool(of: inside) == tool)
        #expect(MessageEnvelope.process(of: inside) == getpid())
        let outside = try MessageEnvelope.request(DaemonRequest.status, build: MessageEnvelope.testBuild)
        #expect(MessageEnvelope.tool(of: outside) == nil && MessageEnvelope.process(of: outside) == getpid())
    }

    // The app's App Intents mark their requests, and a value this build does not know is dropped (ADR-0180).
    @Test func carriesTheOrigin() throws {
        let inside = try AuditContext.$origin.withValue(.shortcuts) {
            try MessageEnvelope.request(DaemonRequest.status, build: MessageEnvelope.testBuild)
        }
        #expect(MessageEnvelope.origin(of: inside) == .shortcuts)
        let outside = try MessageEnvelope.request(DaemonRequest.status, build: MessageEnvelope.testBuild)
        #expect(MessageEnvelope.origin(of: outside) == nil)

        var forged = try MessageEnvelope.encode(DaemonRequest.status)
        forged[MessageEnvelope.originKey] = "login"
        #expect(MessageEnvelope.origin(of: forged) == nil)
        forged[MessageEnvelope.originKey] = Int64(1)
        #expect(MessageEnvelope.origin(of: forged) == nil)
    }
}
