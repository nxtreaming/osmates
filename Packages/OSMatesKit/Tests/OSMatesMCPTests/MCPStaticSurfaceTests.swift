import CryptoKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesMCP
import OSMatesTesting
import Testing

// What a client lists depends on the profile alone, whatever a guest says (ADR-0102): MCP 2026-07-28 asks it of
// tools/list. The sizes and digests printed here are the ADR's evidence, and tools/list keeps to ADR-0120's budget.
@Suite(.timeLimit(.minutes(1))) struct MCPStaticSurfaceTests {
    static let methods: [(String, [String: JSONValue])] = [
        ("server/discover", [:]), ("tools/list", [:]), ("resources/templates/list", [:]), ("skills/list", [:]),
    ]

    struct NoResult: Error {}

    // A response's result as the transport writes it.
    static func line(_ response: JSONValue) throws -> Data {
        guard let result = response["result"], let data = StdioTransport.encoded(result) else { throw NoResult() }
        return data
    }

    // The results of the listing requests, as the transport writes them.
    static func listings(_ harness: Harness) async throws -> [String: Data] {
        var listings: [String: Data] = [:]
        listings["initialize"] = try line(
            try await harness.request(
                1, "initialize",
                ["protocolVersion": "2025-06-18", "capabilities": [:], "clientInfo": ["name": "static-surface"]]))
        for (index, (method, params)) in methods.enumerated() {
            listings[method] = try line(try await harness.modern(index + 2, method, params))
        }
        listings["tools/list (2025-06-18)"] = try line(try await harness.request(10, "tools/list"))
        return listings
    }

    @Test(arguments: AgentProfile.allCases)
    func toolsListIsTheSameWhateverTheGuestSays(_ profile: AgentProfile) async throws {
        let calm = Harness(profile: profile, instructions: VirtualMachineToolbox.instructions)
        let before = try await Self.listings(calm)

        let guest = HostileGuest.agent()
        let control = FakeMachineControl(guest: guest)
        control.report(HostileGuest.workerState())
        let hostile = Harness(control: control, profile: profile, instructions: VirtualMachineToolbox.instructions)
        var spec = VirtualMachineSpec(
            name: "alpine", cpuCount: 1, memorySize: 512 << 20,
            boot: .linuxKernel(LinuxKernelBoot(kernel: URL(filePath: "/Image"), commandLine: "")),
            display: DisplaySpec(width: 1024, height: 768))
        spec.id = VirtualMachineID()
        _ = try await hostile.supervisor.start(spec)
        _ = try await hostile.supervisor.checkIn(spec.id, worker: 7, control: control)
        try await hostile.supervisor.report(.running, detail: nil, for: spec.id)
        // Each profile reads what it may; a tool it leaves out answers with an error.
        let calls: [(String, JSONValue)] = [
            ("vm_info", ["vm": "alpine"]), ("vm_exec", ["vm": "alpine", "argv": ["sh"]]),
            ("screen_elements", ["vm": "alpine"]), ("screen_elements", ["vm": "alpine", "mode": "interactive"]),
            ("screen_elements", ["vm": "alpine", "mode": "skeleton"]),
        ]
        for (index, (tool, arguments)) in calls.enumerated() {
            _ = try await hostile.modern(100 + index, "tools/call", ["name": .string(tool), "arguments": arguments])
        }
        // The changes since a read of another hostile tree (ADR-0142).
        let read = try await hostile.modern(
            110, "tools/call", ["name": "screen_elements", "arguments": ["vm": "alpine"]])
        let id = try #require(read["result"]?["structuredContent"]?["readId"])
        control.guest.accessibilityTree = HostileGuest.tree(elements: 6)
        let changes = try await hostile.modern(
            111, "tools/call", ["name": "screen_elements", "arguments": ["vm": "alpine", "since": id]])
        #expect(changes["result"]?["structuredContent"]?["since"] == id)
        let after = try await Self.listings(hostile)

        #expect(before == after)
        for (method, bytes) in before.sorted(by: { $0.key < $1.key }) {
            let text = String(decoding: bytes, as: UTF8.self)
            #expect(!text.localizedCaseInsensitiveContains(HostileGuest.canary), "\(method)")
            let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            print("ADR-0102 \(profile.rawValue) \(method): \(bytes.count) bytes, SHA-256 \(digest)")
        }
    }

    // The larger of the two largest forms a client gets; CI shows the line as an annotation (ADR-0120).
    @Test(arguments: AgentProfile.allCases)
    func toolsListFitsItsBudget(_ profile: AgentProfile) async throws {
        let modern = Harness(profile: profile, instructions: VirtualMachineToolbox.instructions)
        let legacy = Harness(profile: profile, instructions: VirtualMachineToolbox.instructions)
        try await legacy.initializeLegacy("2025-11-25")
        let forms = [
            try Self.line(try await modern.modern(1, "tools/list")),
            try Self.line(try await legacy.request(2, "tools/list")),
        ]
        let total = forms.map(\.count).max() ?? 0
        let tools = try #require(try JSONDecoder().decode(JSONValue.self, from: forms[1])["tools"]?.arrayValue)
        let sizes = tools.map { ($0["name"]?.stringValue ?? "", StdioTransport.encoded($0)?.count ?? 0) }
        let largest = try #require(sizes.max { $0.1 < $1.1 })

        let fits = total <= ToolSchemaRules.maximumListing && largest.1 <= ToolSchemaRules.maximumTool
        print(
            "::\(fits ? "notice" : "error") title=tools/list budget::\(profile.rawValue): \(total) of "
                + "\(ToolSchemaRules.maximumListing) bytes, \(sizes.count) tools; largest \(largest.0) \(largest.1) of "
                + "\(ToolSchemaRules.maximumTool)")
        #expect(total <= ToolSchemaRules.maximumListing, "\(profile.rawValue) tools/list is \(total) bytes")
        for (name, bytes) in sizes {
            #expect(bytes <= ToolSchemaRules.maximumTool, "\(name) is \(bytes) bytes")
        }
    }

    // JSON escapes a line feed inside a string, so the guest's fake JSON-RPC answer stays inside its result's line.
    @Test func guestTextNeverAddsALine() async throws {
        let control = FakeMachineControl(guest: HostileGuest.agent())
        let harness = Harness(control: control)
        var spec = VirtualMachineSpec(
            name: "alpine", cpuCount: 1, memorySize: 512 << 20,
            boot: .linuxKernel(LinuxKernelBoot(kernel: URL(filePath: "/Image"), commandLine: "")))
        spec.id = VirtualMachineID()
        _ = try await harness.supervisor.start(spec)
        _ = try await harness.supervisor.checkIn(spec.id, worker: 7, control: control)
        try await harness.supervisor.report(.running, detail: nil, for: spec.id)

        let response = try await harness.modern(
            77, "tools/call", ["name": "vm_exec", "arguments": ["vm": "alpine", "argv": ["sh"]]])
        guard let line = StdioTransport.encoded(response) else { throw NoResult() }

        #expect(!line.contains(UInt8(ascii: "\n")))
        let decoded = try #require(try JSONSerialization.jsonObject(with: line) as? [String: Any])
        #expect(decoded["id"] as? Int == 77 && decoded["result"] != nil && decoded["error"] == nil)
        let text = String(decoding: line, as: UTF8.self)
        #expect(!text.unicodeScalars.contains { GuestText.isHidden($0) || (0x7F...0x9F).contains($0.value) })
    }
}
