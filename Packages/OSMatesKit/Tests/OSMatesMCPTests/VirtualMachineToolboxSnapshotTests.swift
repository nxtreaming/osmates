import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesMCP
import OSMatesTesting
import Testing

// vm_snapshots names each snapshot by its identifier first, with why it was taken, what deleting it frees and whether
// it is kept; a revert's result names the snapshot taken before it (ADR-0079).
@Suite(.timeLimit(.minutes(1))) struct VirtualMachineToolboxSnapshotTests {
    func text(_ result: JSONValue) -> String {
        (result["content"]?.arrayValue ?? []).compactMap { $0["text"]?.stringValue }.joined(separator: "\n")
    }

    @Test func snapshotsListIdsOriginSizeAndKept() async throws {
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
        #expect(line.contains("frees about \((3 << 30 as UInt64).formatted(.byteCount(style: .file)))"), "\(line)")
    }

    @Test func aRevertNamesTheSnapshotTakenBefore() async throws {
        let harness = Harness()
        _ = try await harness.supervisor.createMachine(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        _ = try await harness.supervisor.createSnapshot(of: "dev", named: "clean", includingMemory: false)

        let result = try await harness.callTool("vm_revert", ["vm": "dev", "snapshot": "clean", "wait_seconds": 10])

        #expect(text(result).contains("The machine as it was before is snapshot \"Before reverting to clean\""))
    }
}
