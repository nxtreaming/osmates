import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesMCP
import OSMatesTesting
import Testing

// vm_suspend is a job of the operator profile, as vm_stop is; vm_stop refuses a suspended machine without
// discard_memory, and vm_info says what it saved (ADR-0064).
@Suite(.timeLimit(.minutes(1))) struct VirtualMachineToolboxSuspendTests {
    static let suspension = Suspension(
        savedAt: Date(timeIntervalSince1970: 1_790_000_100), hostBuild: "26A434", bytes: 3 << 30, flushed: true,
        networkPath: .direct, discController: false)

    let store = FakeMachineStore()
    let control = FakeMachineControl()

    func text(_ result: JSONValue) -> String {
        (result["content"]?.arrayValue ?? []).compactMap { $0["text"]?.stringValue }.joined(separator: "\n")
    }

    func machine(in harness: Harness) async throws -> MachineConfiguration {
        try await harness.supervisor.createMachine(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
    }

    @Test func suspendsAMachineAsAJob() async throws {
        let harness = Harness(control: control, store: store)
        let machine = try await machine(in: harness)
        _ = try await harness.supervisor.startMachine(named: "dev")
        _ = try await harness.supervisor.checkIn(machine.id, worker: 7, control: control)
        try await harness.supervisor.report(.running, detail: nil, for: machine.id)
        let (store, supervisor) = (store, harness.supervisor)
        control.onSuspend = {
            Task {
                await store.suspend(machine.id, Self.suspension)
                try? await supervisor.report(
                    WorkerReport(.suspended, worker: 7, suspension: Self.suspension), for: machine.id)
            }
            return Self.suspension
        }

        let result = try await harness.callTool("vm_suspend", ["vm": "dev", "wait_seconds": 10])

        #expect(text(result).hasPrefix("Suspended dev. Its memory was saved 2026-09-21T14:15:00Z"), "\(text(result))")
        #expect(text(result).hasSuffix("vm_start resumes it."))
        #expect(control.suspendCount == 1)
    }

    @Test func describesASuspendedMachine() async throws {
        let harness = Harness(control: control, store: store)
        let machine = try await machine(in: harness)
        await store.suspend(machine.id, Self.suspension)

        let info = text(try await harness.callTool("vm_info", ["vm": "dev"]))

        #expect(info.hasPrefix("dev (\(machine.id)) is suspended."), "\(info)")
        #expect(info.contains("Suspended: memory saved 2026-09-21T14:15:00Z"), "\(info)")
        #expect(
            info.contains(
                "`osmates vm start dev` (vm_start) resumes it; `osmates vm stop dev --discard` (vm_stop with "
                    + "discard_memory) discards its memory."), "\(info)")
    }

    @Test func listsASuspendedMachineWithItsSave() async throws {
        let harness = Harness(control: control, store: store)
        let machine = try await machine(in: harness)
        await store.suspend(machine.id, Self.suspension)

        let listed = text(try await harness.callTool("vm_list", [:]))

        #expect(listed.hasPrefix("dev (\(machine.id)): suspended (memory saved 2026-09-21T14:15:00Z"), "\(listed)")
    }

    @Test func stopRefusesASuspendedMachineWithoutDiscard() async throws {
        let harness = Harness(control: control, store: store)
        let machine = try await machine(in: harness)
        await store.suspend(machine.id, Self.suspension)

        let refused = try await harness.callTool("vm_stop", ["vm": "dev"])

        #expect(refused["isError"] == true)
        #expect(text(refused).contains(ServiceError.machineSuspended("dev").description), "\(text(refused))")
        #expect(await store.suspensions[machine.id] != nil)
    }

    @Test func stopDiscardsWhenAsked() async throws {
        let harness = Harness(control: control, store: store)
        let machine = try await machine(in: harness)
        await store.suspend(machine.id, Self.suspension)

        let result = try await harness.callTool("vm_stop", ["vm": "dev", "discard_memory": true])

        #expect(text(result) == "Discarded dev's saved memory; it is stopped.")
        #expect(await store.suspensions[machine.id] == nil)
    }

    @Test func startResumes() async throws {
        let harness = Harness(control: control, store: store)
        let machine = try await machine(in: harness)
        await store.suspend(machine.id, Self.suspension)

        _ = try await harness.callTool("vm_start", ["name": "dev", "wait_seconds": 0])
        // The job launches the worker after vm_start returns.
        while try await harness.supervisor.virtualMachines().first?.state != .starting {
            try await Task.sleep(for: .milliseconds(10))
        }
        let assignment = try await harness.supervisor.checkIn(machine.id, worker: 7, control: control)

        #expect(assignment.spec.savedState == .suspension)
    }

    @Test func guestAndScreenToolsNameHowASuspendedMachineResumes() async throws {
        let harness = Harness(control: control, store: store)
        let machine = try await machine(in: harness)
        await store.suspend(machine.id, Self.suspension)

        for (tool, arguments) in [
            ("vm_exec", ["vm": "dev", "argv": ["true"]]), ("screen_capture", ["vm": "dev"]),
            ("input_actions", ["vm": "dev", "actions": [["action": "left_click", "coordinate": [1, 1]]]]),
            ("vm_read_clipboard", ["vm": "dev"]), ("screen_elements", ["vm": "dev"]),
        ] as [(String, JSONValue)] {
            let refused = try await harness.callTool(tool, arguments)

            #expect(refused["isError"] == true, "\(tool)")
            #expect(
                text(refused).hasPrefix(ServiceError.machineSuspended("dev").description), "\(tool): \(text(refused))")
            // ADR-0104: the calls that resume it and that discard its memory, as the result's actions.
            #expect(text(refused).contains(#"To start dev, call vm_start with {"name":"dev"}."#), "\(text(refused))")
            #expect(text(refused).contains(#"call vm_stop with {"discard_memory":true,"vm":"dev"}"#))
        }
    }

    @Test func toolsNameTheDiscardOfASuspensionThatCannotBeRead() async throws {
        let harness = Harness(control: control, store: store)
        let machine = try await machine(in: harness)
        await store.suspendUnreadably(machine.id, because: "suspension.json has no key bytes")

        let refused = try await harness.callTool("vm_exec", ["vm": "dev", "argv": ["true"]])

        #expect(refused["isError"] == true)
        #expect(text(refused).contains("cannot be resumed"), "\(text(refused))")
        #expect(text(refused).contains(#"call vm_stop with {"discard_memory":true,"vm":"dev"}"#), "\(text(refused))")
    }

    @Test func vmSuspendIsAStopOfTheOperatorProfile() throws {
        #expect(VirtualMachineToolbox.operations["vm_suspend"] == [.stop])
        #expect(VirtualMachineToolbox.allows(.operator, "vm_suspend"))
        #expect(!VirtualMachineToolbox.allows(.readOnly, "vm_suspend"))
        let tool = try #require(VirtualMachineToolbox.allTools.first { $0.name == "vm_suspend" })
        #expect(tool.supportsTasks)
        let stop = try #require(VirtualMachineToolbox.allTools.first { $0.name == "vm_stop" })
        #expect(stop.inputSchema["properties"]?["discard_memory"]?["type"] == "boolean")
    }
}
