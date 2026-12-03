import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesMCP
import OSMatesTesting
import Testing

// vm_create's engine for a Linux server, and vm_info's line of what the machine has there (ADR-0187).
@Suite(.timeLimit(.minutes(1))) struct VirtualMachineToolboxEngineTests {
    let store = FakeMachineStore()
    let harness: Harness

    init() {
        harness = Harness(store: store)
    }

    func text(_ result: JSONValue) -> String {
        (result["content"]?.arrayValue ?? []).compactMap { $0["text"]?.stringValue }.joined(separator: "\n")
    }

    @Test func createsALinuxServerOnTheEngine() async throws {
        let result = try await harness.callTool(
            "vm_create", ["name": "dev", "image": "ubuntu-26.04", "engine": "hypervisor", "wait_seconds": 10])
        #expect(result["isError"] != true, "\(text(result))")
        let machine = try #require(await store.configurations.values.first)
        #expect(machine.engine == .hypervisor && machine.chosenEngine == .hypervisor)

        let info = try await harness.callTool("vm_info", ["vm": "dev"])
        #expect(
            text(info).contains(
                "It runs on the OSMates engine, with the Mac's battery, back and forward mouse buttons, sound and "
                    + "snapshots with memory and suspend; without Rosetta and Secure Boot."),
            "\(text(info))")
        #expect(info["structuredContent"]?["configuration"]?["engine"] == "hypervisor")
        #expect(info["structuredContent"]?["engine"]?["lacks"]?.arrayValue?.count == 2)
    }

    // On macOS 26.4 Apple Virtualization has no Secure Boot either, so the engine lacks Rosetta alone (ADR-0223).
    @Test func vmInfoSaysWhatTheEngineLacksOnThisMac() async throws {
        let floor = Harness(store: store, host: .fakeOnTheFloor)
        let result = try await floor.callTool(
            "vm_create", ["name": "dev", "image": "ubuntu-26.04", "engine": "hypervisor", "wait_seconds": 10])
        #expect(result["isError"] != true, "\(text(result))")
        let info = try await floor.callTool("vm_info", ["vm": "dev"])
        #expect(text(info).contains("; without Rosetta."), "\(text(info))")
        #expect(info["structuredContent"]?["engine"]?["lacks"]?.arrayValue?.count == 1)
    }

    @Test func refusesAnEngineTheImageDoesNotRunOn() async throws {
        let refused = try await harness.callTool(
            "vm_create",
            ["name": "srv", "image": "ubuntu-26.04-server-iso", "engine": "hypervisor", "wait_seconds": 10])
        #expect(refused["isError"] == true)
        #expect(
            text(refused) == MachineRequestProblem(.engine, .engineNotForTemplate(.hypervisor)).description,
            "\(text(refused))")
        let unknown = try await harness.callTool("vm_create", ["name": "dev", "engine": "qemu"])
        #expect(unknown["isError"] == true)
        #expect(text(unknown).contains("engine is virtualization or hypervisor"), "\(text(unknown))")
        #expect(await store.records.isEmpty)
    }
}
