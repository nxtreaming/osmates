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
        account: GuestAccount(user: "me"))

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

    @Test func describesADiskThatMayStallWindows() {
        let text = VirtualMachineToolbox.describe(
            Self.info(DiskUsage(size: 64 << 30, allocated: 49_896 << 20, layout: Self.layout(812_345)))
        ).description

        #expect(
            text.contains(
                "Its disk image is in 812,345 pieces on the Mac, so snapshots and clones pause it longer. While Windows "
                    + "runs, a snapshot, a clone or a snapshot's deletion can stall it, so each is refused unless "
                    + "forced. Run `osmates vm compact windev` while it is stopped to rewrite it."),
            "\(text)")
    }

    // The refusal names the step with force, and a clone's is the agent's own call again (ADR-0053).
    @Test(.timeLimit(.minutes(1))) func snapshotsAndClonesRunningWindowsOnAStallingDiskOnlyWithForce() async throws {
        let store = FakeMachineStore()
        let harness = Harness(store: store)
        let supervisor = harness.supervisor
        try await store.update(Self.machine)
        await store.setDiskUsage(DiskUsage(size: 64 << 30, allocated: 49_896 << 20), of: Self.machine.id)
        await store.setLayout(Self.layout(812_345), of: Self.machine.id)
        while try await supervisor.info(of: "windev").disk?.layout == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        _ = try await supervisor.startMachine(named: "windev")
        _ = try await supervisor.checkIn(Self.machine.id, worker: 7, control: FakeMachineControl())
        try await supervisor.report(.running, detail: nil, for: Self.machine.id)
        func text(_ result: JSONValue) -> String {
            (result["content"]?.arrayValue ?? []).compactMap { $0["text"]?.stringValue }.joined()
        }

        let refused = try await harness.callTool("vm_snapshot", ["vm": "windev", "name": "before"])
        #expect(refused["structuredContent"]?["error"]?["code"] == "fragmentedDiskWhileRunning")
        #expect(
            text(refused).contains(
                "To take the snapshot of windev anyway, call vm_snapshot with "
                    + #"{"force":true,"name":"before","vm":"windev"}."#), "\(text(refused))")
        let taken = try await harness.callTool("vm_snapshot", ["vm": "windev", "name": "before", "force": true])
        #expect(taken["isError"] != true, "\(text(taken))")

        let clone = try await harness.callTool("vm_clone", ["source": "windev", "name": "copy"])
        #expect(clone["structuredContent"]?["error"]?["code"] == "fragmentedDiskWhileRunning")
        #expect(
            text(clone).contains("To clone windev anyway, call vm_clone again with the same arguments and force true."),
            "\(text(clone))")
        let cloned = try await harness.callTool("vm_clone", ["source": "windev", "name": "copy", "force": true])
        #expect(cloned["isError"] != true, "\(text(cloned))")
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

    // The bundle after the disk, and each snapshot's disk and files, in GiB (ADR-0124 point 5).
    @Test(.timeLimit(.minutes(1))) func saysWhatTheBundleAndEachSnapshotTake() async throws {
        let snapshot = SnapshotRecord(
            name: "before-update", includesMemory: false,
            hardware: MachineHardware(cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30, display: nil))
        var info = Self.info(DiskUsage(size: 64 << 30, allocated: 13_314_398_618))
        info.snapshots = [snapshot]
        info.space = MachineSpace(
            bundle: SpaceUsage(logical: 70 << 30, allocated: 17_179_869_184),
            snapshots: [SnapshotSpace(id: snapshot.id, usage: SpaceUsage(logical: 64 << 30, allocated: 3_328_599_655))])

        let lines = VirtualMachineToolbox.describe(info).description.split(separator: "\n").map(String.init)

        let disk = try #require(lines.firstIndex(of: "Its disk takes 12.4 of 64 GiB on the Mac."))
        #expect(lines[disk + 1] == "Its bundle takes 16.0 GiB on the Mac, snapshots 3.1 GiB of it.")
        #expect(lines.contains("Snapshots: before-update (64 GiB disk, files 3.1 GiB)."))

        info.space = nil
        let unasked = VirtualMachineToolbox.describe(info).description
        #expect(!unasked.contains("Its bundle takes"))
        #expect(unasked.contains("Snapshots: before-update (64 GiB disk)."))

        let store = FakeMachineStore()
        let harness = Harness(store: store)
        try await store.update(Self.machine)
        await store.setSpace(
            MachineSpace(bundle: SpaceUsage(logical: 1 << 30, allocated: 1 << 30)), of: Self.machine.id)
        let result = try await harness.callTool("vm_info", ["vm": "windev"])
        #expect(result["structuredContent"]?["space"]?["bundle"]?["allocated"]?.intValue == 1 << 30)
        #expect(await store.spaceReads == 1, "vm_info asks")
        _ = try await harness.callTool("vm_list", [:])
        #expect(await store.spaceReads == 1, "vm_list does not")
    }

    // A throwaway run's clone goes with its run (ADR-0124 point 9).
    @Test func saysARunsCloneGoesWithItsRun() {
        var machine = Self.machine
        machine.isEphemeral = true
        machine.owner = MachineOwner(processIdentifier: 321, startedAt: .now)
        let owned = MachineInfo(
            status: VirtualMachineStatus(id: machine.id, name: "windev", state: .running), configuration: machine)
        #expect(VirtualMachineToolbox.describe(owned).description.contains("It stops when host process 321 exits."))

        machine.ownedByRun = true
        let run = MachineInfo(
            status: VirtualMachineStatus(id: machine.id, name: "windev", state: .running), configuration: machine)
        let text = VirtualMachineToolbox.describe(run).description
        #expect(text.contains("It goes when its run ends.") && !text.contains("host process"))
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
