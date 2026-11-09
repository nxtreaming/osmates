import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesMCP
import OSMatesTesting
import Testing

// vm_clone and vm_run without source take the template for agents (ADR-0162).
@Suite(.timeLimit(.minutes(1))) struct VirtualMachineToolboxAgentTemplateTests {
    static let since = Date(timeIntervalSince1970: 1_800_000_000)

    func text(_ result: JSONValue) -> String {
        (result["content"]?.arrayValue ?? []).compactMap { $0["text"]?.stringValue }.joined(separator: "\n")
    }

    @Test func clonesTheTemplateForAgentsWhenNoSourceIsNamed() async throws {
        let store = FakeMachineStore()
        let harness = Harness(store: store)

        let refused = try await harness.callTool("vm_clone", ["name": "web", "preset": "agent-sandbox"])
        #expect(refused["isError"] == true)
        #expect(text(refused).contains("There is no template for agents yet"), "\(text(refused))")

        let template = MachineConfiguration(
            name: "agent-linux", cpuCount: 2, memorySize: 1 << 30, diskSize: 8 << 30, network: nil,
            source: ImageSource(image: AgentTemplate.image), account: GuestAccount(user: "dat"),
            templateSince: Self.since)
        try await store.update(template)
        let cloned = try await harness.callTool("vm_clone", ["name": "web", "preset": "agent-sandbox"])

        #expect(cloned["isError"] != true, "\(text(cloned))")
        #expect(text(cloned).hasPrefix("Cloned agent-linux as web"), "\(text(cloned))")
        #expect(cloned["structuredContent"]?["origin"]?["name"] == "agent-linux")
        #expect(cloned["structuredContent"]?["preset"] == "agent-sandbox")

        let snapshot = try await harness.callTool("vm_clone", ["name": "api", "snapshot": "clean"])
        #expect(snapshot["isError"] == true && text(snapshot).contains("snapshot goes with a source"))
    }

    // osmatesd's job finds or makes the template; the request names none.
    @Test func runsWithoutASource() async throws {
        let harness = Harness()
        let started = try await harness.callTool("vm_run", ["argv": ["true"], "wait_seconds": 0])

        #expect(started["isError"] != true, "\(text(started))")
        let job = try #require(started["structuredContent"]?["job"])
        let status = try #require(try await harness.jobs.jobs().first)
        #expect(status.summary == "Run true in a clone of the template for agents")
        _ = try await harness.callTool("job_cancel", ["job": job])

        let refused = try await harness.callTool("vm_run", ["argv": ["true"], "snapshot": "clean"])
        #expect(refused["isError"] == true && text(refused).contains("snapshot goes with a source"))
    }
}
