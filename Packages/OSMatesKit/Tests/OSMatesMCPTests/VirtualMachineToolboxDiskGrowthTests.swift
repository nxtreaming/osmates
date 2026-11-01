import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesMCP
import OSMatesTesting
import Testing

// vm_grow_disk, and what vm_info and vm info say of a growth the guest has yet to make (ADR-0088).
extension VirtualMachineToolboxDiskTests {
    static func shown(_ result: JSONValue) -> String {
        (result["content"]?.arrayValue ?? []).compactMap { $0["text"]?.stringValue }.joined(separator: "\n")
    }

    @Test(.timeLimit(.minutes(1))) func growsAStoppedMachinesDiskAsAJob() async throws {
        let store = FakeMachineStore()
        let harness = Harness(store: store)
        try await store.update(Self.machine)

        let result = try await harness.callTool("vm_grow_disk", ["vm": "windev", "size_gib": 72, "wait_seconds": 30])

        let text = Self.shown(result)
        #expect(result["isError"] == nil, "\(text)")
        #expect(text.hasPrefix("Grew the disk of windev to 72 GiB in "))
        #expect(
            text.hasSuffix(
                " s. Its guest grows its system volume to fill it at its next start; vm_info shows it until then and "
                    + "why, and vm_events says when the volume grew."))
        #expect(result["structuredContent"]?["after"]?.intValue == 72 << 30)
        #expect(await store.growths.map(\.plan.size) == [72 << 30])

        let again = try await harness.callTool("vm_grow_disk", ["vm": "windev", "size_gib": 72, "wait_seconds": 30])
        #expect(
            Self.shown(again)
                == "windev's guest grows its system volume at its next start if it does not fill the disk; vm_info "
                + "shows it until then and why, and vm_events says when the volume grew.")
        let info = try await harness.callTool("vm_info", ["vm": "windev"])
        #expect(Self.shown(info).contains("Its guest grows its system volume to fill the disk at its next start."))
        #expect(info["structuredContent"]?["configuration"]?["partitionGrowth"]?["diskSize"]?.intValue == 72 << 30)
    }

    @Test(.timeLimit(.minutes(1))) func refusesASizeOutOfRangeOrSmaller() async throws {
        let store = FakeMachineStore()
        let harness = Harness(store: store)
        try await store.update(Self.machine)

        for size: JSONValue in [0, 3, 2049, "72"] {
            let result = try await harness.callTool("vm_grow_disk", ["vm": "windev", "size_gib": size])
            #expect(result["isError"] == true, "\(size)")
            #expect(Self.shown(result) == "size_gib is the disk's new size, from 4 to 2048.")
        }
        let smaller = try await harness.callTool("vm_grow_disk", ["vm": "windev", "size_gib": 63, "wait_seconds": 30])
        #expect(Self.shown(smaller).contains("A disk only grows: windev's is 64 GiB."), "\(Self.shown(smaller))")
        #expect(await store.growths.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func refusesAWaitPastThirtySecondsBeforeTheJob() async throws {
        let store = FakeMachineStore()
        let harness = Harness(store: store)
        try await store.update(Self.machine)
        let arguments: JSONValue = ["vm": "windev", "size_gib": 72, "wait_seconds": 60]

        let result = try await harness.callTool("vm_grow_disk", arguments)
        let tasks = try #require(
            try await harness.modern(
                1, "tools/call", ["name": "vm_grow_disk", "arguments": arguments], meta: Harness.tasksMeta)["result"])

        for refused in [result, tasks] {
            #expect(refused["isError"] == true)
            #expect(Self.shown(refused) == "wait_seconds must be between 0 and 30; follow longer work with job_status.")
        }
        #expect(await store.growths.isEmpty)
        #expect(try await harness.jobs.jobs().isEmpty)
    }

    @Test func describesThePendingGrowth() {
        var machine = Self.machine
        machine.diskSize = 72 << 30
        machine.partitionGrowth = .pending(72 << 30)
        #expect(
            VirtualMachineToolbox.describe(machine.partitionGrowth!, of: machine).description
                == "Its guest grows its system volume to fill the disk at its next start.")
        machine.partitionGrowth?.problem = "Windows sees a disk of 68719476736 bytes, not 77309411328"
        #expect(
            VirtualMachineToolbox.describe(machine.partitionGrowth!, of: machine).description
                == "Its guest's system volume did not grow yet: Windows sees a disk of 68719476736 bytes, not "
                + "77309411328; it tries again at the next start.")
        machine.partitionGrowth = PartitionGrowth(
            diskSize: 72 << 30, problem: "diskpart exited with 2147749890", retries: false, failures: 3)
        #expect(
            VirtualMachineToolbox.describe(machine.partitionGrowth!, of: machine).description
                == "Its guest's system volume did not grow: diskpart exited with 2147749890. "
                + "`osmates vm set windev --disk 72G` or vm_grow_disk asks again.")

        let info = MachineInfo(
            status: VirtualMachineStatus(id: machine.id, name: "windev", state: .stopped), configuration: machine)
        #expect(
            VirtualMachineToolbox.describe(info).description.contains("did not grow: diskpart exited with 2147749890."))
    }

    // macOS grows its system container only through the agent, which someone installs in the guest (ADR-0019).
    @Test func tellsAMacOSGuestHowToGrowWithoutTheAgent() {
        var machine = Self.machine
        machine.operatingSystem = .macOS
        let text = VirtualMachineToolbox.describe(PartitionGrowth.pending(80 << 30), of: machine).description
        #expect(text.contains("through the OSMates agent, which /Volumes/My Shared Files/OSMates Agent.pkg installs"))
        #expect(text.contains("`sudo diskutil apfs resizeContainer <APFS Container in diskutil info /> 0`"))
    }

    @Test func describesAGrowthUnderWay() {
        let job = JobID()
        var info = Self.info(nil)
        info.diskGrowth = job
        #expect(
            VirtualMachineToolbox.describe(info).description.contains(
                "Its disk is growing (job \(job)); wait for it or cancel it.")
        )
    }

    @Test func describesTheJobsResult() {
        let moved = DiskGrowthResult(
            before: 64 << 30, after: 80 << 30, movedRecovery: 5_368_664_064, askedGuestAgain: false,
            elapsed: .milliseconds(41_600))
        #expect(
            VirtualMachineToolbox.describe(
                moved, of: "mac", info: "`osmates vm info mac`", events: "`osmates vm events mac`"
            ).description
                == "Grew the disk of mac to 80 GiB in 42 s after moving its recovery container to the disk's end "
                + "(5 GiB written). Its guest grows its system volume to fill it at its next start; `osmates vm info "
                + "mac` shows it until then and why, and `osmates vm events mac` says when the volume grew.")
        let again = DiskGrowthResult(
            before: 80 << 30, after: 80 << 30, askedGuestAgain: true, elapsed: .milliseconds(0))
        #expect(
            VirtualMachineToolbox.describe(again, of: "mac", info: "vm_info", events: "vm_events").description
                == "mac's guest grows its system volume at its next start if it does not fill the disk; vm_info shows "
                + "it until then and why, and vm_events says when the volume grew.")
    }

    @Test func anOperatorGrowsADiskAndAReaderDoesNot() throws {
        #expect(VirtualMachineToolbox.operations["vm_grow_disk"] == [.growDisk])
        #expect(VirtualMachineToolbox.allows(.operator, "vm_grow_disk"))
        #expect(!VirtualMachineToolbox.allows(.readOnly, "vm_grow_disk"))
        let tool = try #require(VirtualMachineToolbox.allTools.first { $0.name == "vm_grow_disk" })
        #expect(tool.annotations["readOnlyHint"] == false)
        #expect(tool.inputSchema["required"] == ["vm", "size_gib"])
    }
}
