import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesMCP
import OSMatesTesting
import Testing

// What vm_info and vm info say of a disk image in many pieces and of a snapshot that holds the machine; no tool
// compacts (ADR-0053).
@Suite struct VirtualMachineToolboxDiskTests {
    static let machine = MachineConfiguration(
        name: "windev", operatingSystem: .windows, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30, network: nil,
        account: GuestAccount(user: "dat"))

    static func layout(_ extents: Int) -> DiskLayout {
        DiskLayout(extents: extents, compactedSize: 48 << 30)
    }

    static func info(_ disk: DiskUsage?, state: VirtualMachineState = .stopped, detail: String? = nil) -> MachineInfo {
        MachineInfo(
            status: VirtualMachineStatus(id: machine.id, name: "windev", state: state, detail: detail),
            configuration: machine, disk: disk)
    }

    @Test func describesAFragmentedDisk() {
        let text = VirtualMachineToolbox.describe(
            Self.info(DiskUsage(size: 64 << 30, allocated: 49_896 << 20, layout: Self.layout(295_835)))
        ).description

        #expect(
            text.contains(
                "Its disk image is in 295,835 pieces on the Mac, so snapshots and clones pause it longer. Run "
                    + "`osmates vm compact windev` while it is stopped to rewrite it."))
    }

    // In the unit the disk is set in, after the resources (ADR-0075).
    @Test(.timeLimit(.minutes(1))) func describesWhatTheDiskTakes() async throws {
        let disk = DiskUsage(size: 64 << 30, allocated: 13_314_398_618)
        let lines = VirtualMachineToolbox.describe(Self.info(disk)).description.split(separator: "\n")
        let resources = try #require(lines.firstIndex { $0.contains("64 GiB disk") })

        #expect(lines.dropFirst(resources + 1).first == "Its disk takes 12.4 of 64 GiB on the Mac.")
        #expect(!VirtualMachineToolbox.describe(Self.info(nil)).description.contains("Its disk takes"))

        let store = FakeMachineStore()
        let harness = Harness(store: store)
        try await store.update(Self.machine)
        await store.setDiskUsage(disk, of: Self.machine.id)
        let info = try await harness.callTool("vm_info", ["vm": "windev"])
        #expect(info["structuredContent"]?["disk"]?["size"]?.intValue == 64 << 30)
        #expect(info["structuredContent"]?["disk"]?["allocated"]?.intValue == 13_314_398_618)
    }

    @Test func saysNothingForACompactDisk() {
        for disk in [
            DiskUsage(size: 64 << 30, allocated: 49_896 << 20, layout: Self.layout(69_000)),
            DiskUsage(size: 64 << 30, allocated: 1 << 30, layout: Self.layout(19_999)),
            DiskUsage(size: 64 << 30, allocated: 49_896 << 20), nil,
        ] {
            #expect(!VirtualMachineToolbox.describe(Self.info(disk)).description.contains("pieces"))
        }
    }

    // Whoever started the job: the disk is not offered for compaction again meanwhile.
    @Test func describesACompactionUnderWay() {
        let job = JobID()
        var info = Self.info(DiskUsage(size: 64 << 30, allocated: 49_896 << 20, layout: Self.layout(295_835)))
        info.compaction = job

        let text = VirtualMachineToolbox.describe(info).description

        #expect(text.contains("Its disk image is being compacted (job \(job)); wait for it or cancel it."))
        #expect(!text.contains("vm compact"))
    }

    @Test(.timeLimit(.minutes(1))) func listsAndDescribesACompactionStartedElsewhere() async throws {
        let store = FakeMachineStore()
        let harness = Harness(store: store)
        try await store.update(Self.machine)
        await store.holdCompactions()
        let job = JobID()
        let compaction = Task { try await harness.supervisor.compactDisk(named: "windev", job: job) { _ in } }
        for _ in 0..<200 where await store.compactions.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }

        let list = try await harness.callTool("vm_list", ["include_stopped": true])
        let info = try await harness.callTool("vm_info", ["vm": "windev"])
        await store.releaseCompactions()
        _ = try await compaction.value

        let listed = (list["content"]?.arrayValue ?? []).compactMap { $0["text"]?.stringValue }.joined()
        let described = (info["content"]?.arrayValue ?? []).compactMap { $0["text"]?.stringValue }.joined()
        #expect(listed.contains("windev (\(Self.machine.id)): stopped, no display, compacting its disk (job \(job))"))
        #expect(described.contains("Its disk image is being compacted (job \(job))"))
        #expect(info["structuredContent"]?["compaction"]?.stringValue == job.description)
    }

    @Test func describesASnapshotInProgress() {
        let text = VirtualMachineToolbox.describe(Self.info(nil, state: .running, detail: "Taking a snapshot."))
            .description

        #expect(text.hasPrefix("windev (\(Self.machine.id)) is running: Taking a snapshot."))
    }

    @Test func offersNoToolToCompact() {
        #expect(!VirtualMachineToolbox.allTools.contains { $0.name.contains("compact") })
    }
}
