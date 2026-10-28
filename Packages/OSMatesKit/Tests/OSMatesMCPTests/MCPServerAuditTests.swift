import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesMCP
import OSMatesTesting
import Testing

// What `osmates mcp` asks while it answers a request carries the tool or method and the request's id (ADR-0098
// point 13).
extension VirtualMachineToolboxTests {
    @Test func namesTheToolCallInItsRequests() async throws {
        try await startMachine()
        _ = try await harness.modern(41, "tools/call", ["name": "screen_capture", "arguments": ["vm": "alpine"]])
        #expect(control.screenshotTools.last == AuditToolCall(name: "screen_capture", call: "41"))

        _ = try await harness.modern(42, "resources/read", ["uri": "osmates://alpine/screen"])
        #expect(control.screenshotTools.last == AuditToolCall(name: "resources/read", call: "42"))
        #expect(control.screenshotTools.count == 2)
    }
}
