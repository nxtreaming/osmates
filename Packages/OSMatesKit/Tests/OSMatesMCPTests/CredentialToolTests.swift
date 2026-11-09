import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesMCP
import OSMatesTesting
import Testing

// vm_info lists a machine's grants with their placeholders and never a value, and no tool manages credentials
// (ADR-0160 point 11).
@Suite(.timeLimit(.minutes(1))) struct CredentialToolTests {
    static let value = "ghp_4f2a9c0e1b7d"

    @Test func vmInfoListsGrantsWithoutAValue() async throws {
        let credentials = CredentialLibrary(store: FakeCredentialStore())
        let harness = Harness(credentials: credentials)
        var request = MachineRequest(
            name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30)
        request.egress = EgressPolicy(mode: .allowlist, rules: [try EgressRule("preset:github")])
        _ = try await harness.supervisor.createMachine(request)
        _ = try await harness.supervisor.addCredential(
            CredentialRequest(
                name: "gh",
                uses: [
                    CredentialUse(
                        host: CredentialHost(name: "api.github.com"),
                        place: .header(field: "Authorization", prefix: "Bearer "))
                ], variable: "GH_TOKEN"),
            value: Data(Self.value.utf8))
        let summary = try await harness.supervisor.grantCredential(
            CredentialGrantRequest(credential: "gh", machine: "dev"))
        let placeholder = try #require(summary.grants.first?.placeholder)

        let result = try await harness.callTool("vm_info", ["vm": "dev"])
        let text = result["content"]?.arrayValue?.first?["text"]?.stringValue ?? ""
        #expect(text.contains("Credential gh: placeholder \(placeholder) in $GH_TOKEN"))
        let listed = result["structuredContent"]?["credentials"]?.arrayValue?.first
        #expect(listed?["name"]?.stringValue == "gh")
        #expect(listed?["grants"]?.arrayValue?.first?["placeholder"]?.stringValue == placeholder)
        let encoded = String(decoding: try JSONEncoder().encode(result), as: UTF8.self)
        #expect(!encoded.contains(Self.value))
    }

    @Test func noToolManagesCredentials() async throws {
        let harness = Harness()
        let tools = try await harness.modern(1, "tools/list")["result"]?["tools"]?.arrayValue ?? []
        #expect(!tools.isEmpty)
        #expect(!tools.contains { ($0["name"]?.stringValue ?? "").contains("credential") })
    }
}
