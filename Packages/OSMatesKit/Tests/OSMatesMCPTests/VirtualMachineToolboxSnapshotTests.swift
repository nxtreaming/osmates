import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesMCP

// vm_snapshots leaves out what deleting each frees; a revert's result names the snapshot taken before it (ADR-0079).
@Suite(.timeLimit(.minutes(1))) struct VirtualMachineToolboxSnapshotTests {
    func text(_ result: JSONValue) -> String {
        (result["content"]?.arrayValue ?? []).compactMap { $0["text"]?.stringValue }.joined(separator: "\n")
    }

    @Test func snapshotsListIdsOriginAndKeptWithoutWhatDeletingFrees() async throws {
        let store = FakeMachineStore()
        let harness = Harness(store: store)
        _ = try await harness.supervisor.createMachine(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        let snapshot = try await harness.supervisor.createSnapshot(of: "dev", named: "clean", includingMemory: false)
        _ = try await harness.supervisor.editSnapshot("clean", of: "dev", SnapshotEdit(isKept: true))
        await store.setReclaimable(3 << 30, of: snapshot.id)

        let line = text(try await harness.callTool("vm_snapshots", ["vm": "dev"]))

        #expect(line.hasPrefix("\(snapshot.id) clean (disk, "))
        #expect(line.contains("taken by hand") && line.contains("kept"))
        #expect(!line.contains("frees"), "\(line)")
        #expect(await store.reclaimableReads == 0)
    }

    // `snapshot list` asks for what deleting each frees and shares the line.
    @Test func aLineSaysWhatDeletingFreesWhenTheListingHasIt() {
        let record = SnapshotRecord(
            name: "clean", includesMemory: false,
            hardware: MachineHardware(cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30, display: nil))

        let line = VirtualMachineToolbox.describe(
            SnapshotDetails(record: record, reclaimableBytes: 3 << 30, hasScreen: true)
        ).description

        #expect(line.contains("frees about \((3 << 30 as UInt64).formatted(.byteCount(style: .file)))"), "\(line)")
    }

    // ADR-0094: the versions on either side of the update.
    @Test func saysWhichUpdateASnapshotCameBefore() {
        let record = SnapshotRecord(
            name: "Before OSMates 0.3.0", includesMemory: false,
            origin: .beforeUpdate(
                from: AppBuild(version: "0.2.0", signature: "aaaa1111"),
                to: AppBuild(version: "0.3.0", signature: "bbbb2222")),
            hardware: MachineHardware(cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30, display: nil))

        let line = VirtualMachineToolbox.describe(
            SnapshotDetails(record: record, reclaimableBytes: nil, hasScreen: false)
        ).description

        #expect(line.hasPrefix("\(record.id) Before OSMates 0.3.0 (disk, "), "\(line)")
        #expect(line.contains("before its first start on OSMates 0.3.0, after 0.2.0"), "\(line)")
    }

    // A snapshot without memory takes no wait, but a wrong one is still refused.
    @Test func refusesAWaitPastThirtySecondsBeforeTheSnapshot() async throws {
        let harness = Harness()
        _ = try await harness.supervisor.createMachine(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))

        for memory in [false, true] {
            let result = try await harness.callTool(
                "vm_snapshot", ["vm": "dev", "name": "clean", "include_memory": .bool(memory), "wait_seconds": 45])
            #expect(result["isError"] == true)
            #expect(text(result) == "wait_seconds must be between 0 and 30; follow longer work with job_status.")
        }
        #expect(try await harness.supervisor.snapshots(of: "dev", includingReclaimableBytes: false).isEmpty)
        #expect(try await harness.jobs.jobs().isEmpty)
    }

    @Test func refusesASnapshotNameBeforeTheJob() async throws {
        let harness = Harness()
        _ = try await harness.supervisor.createMachine(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))

        let result = try await harness.callTool("vm_snapshot", ["vm": "dev", "name": " ", "include_memory": true])

        #expect(result["isError"] == true)
        #expect(text(result) == SnapshotError.invalidName(" ").description)
        #expect(try await harness.jobs.jobs().isEmpty)
    }

    @Test func aRevertNamesTheSnapshotTakenBefore() async throws {
        let harness = Harness()
        _ = try await harness.supervisor.createMachine(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        _ = try await harness.supervisor.createSnapshot(of: "dev", named: "clean", includingMemory: false)

        let result = try await harness.callTool("vm_revert", ["vm": "dev", "snapshot": "clean", "wait_seconds": 10])

        #expect(text(result).contains("The machine as it was before is snapshot \"Before reverting to clean\""))
    }

    // ADR-0079 point 13: the snapshot before holds the disks only, and the result says why.
    @Test func aRevertNamesTheSnapshotBeforeAndWhyItHoldsNoMemory() throws {
        let before = SnapshotRecord(
            name: "Before reverting to clean", includesMemory: false,
            hardware: MachineHardware(cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30, display: nil))
        let reason = "dev's memory was not saved first, because its guest has no driver."
        let result = RevertResult(
            status: VirtualMachineStatus(id: VirtualMachineID(), name: "dev", state: .running), savedBefore: before,
            notSavedBecause: reason)

        let rendered = VirtualMachineToolbox.render(.reverted(result), of: "dev")

        let line = rendered.content.compactMap { if case .text(let text) = $0 { text } else { nil } }.joined()
        #expect(
            line
                == "Reverted dev; it is running. The machine as it was before is snapshot "
                + "\"Before reverting to clean\" (\(before.id)). \(reason)")
    }
}
