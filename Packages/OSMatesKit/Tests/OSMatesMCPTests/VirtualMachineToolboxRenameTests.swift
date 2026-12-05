import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesMCP
import OSMatesTesting
import Testing

// vm_rename gives a machine a new name and keeps its host name; vm_list and vm_info say both when they differ, and `vm`
// takes either (ADR-0235).
extension VirtualMachineToolboxTests {
    @Test func vmRenameKeepsTheHostName() async throws {
        let store = FakeMachineStore()
        try await store.update(Self.macOS(version: "27.0.1"))
        let harness = Harness(store: store)

        let result = try await harness.callTool("vm_rename", ["vm": "mac", "name": " Build  Server "])

        let said = text(result)
        #expect(result["isError"] != true, "\(said)")
        #expect(said == "Renamed mac to Build Server. Its host name stays mac.", "\(said)")
        #expect(result["structuredContent"]?["name"] == "Build Server")
        #expect(result["structuredContent"]?["hostName"] == "mac")
        let info = try await harness.callTool("vm_info", ["vm": "MAC"])
        #expect(text(info).contains("Its host name is mac."), "\(text(info))")
        let listed = try await harness.callTool("vm_list", ["include_stopped": true])
        #expect(text(listed).contains("Build Server (host name mac, "), "\(text(listed))")
    }

    @Test func vmRenameRefusesWhatIsNoName() async throws {
        let store = FakeMachineStore()
        try await store.update(Self.macOS(version: "27.0.1"))
        let harness = Harness(store: store)

        let result = try await harness.callTool("vm_rename", ["vm": "mac", "name": "a/b"])

        #expect(result["isError"] == true)
        #expect(text(result).contains("A name can't have a slash or a colon."), "\(text(result))")
    }
}
