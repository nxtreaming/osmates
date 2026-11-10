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

        let lines = text(try await harness.callTool("vm_snapshots", ["vm": "dev"])).split(separator: "\n")
        let line = try #require(lines.last)

        #expect(lines.count == 2)
        #expect(line.hasPrefix("\(snapshot.id) clean (disk, "))
        #expect(line.contains("taken by hand") && line.contains("kept"))
        #expect(!line.contains("frees"), "\(line)")
        #expect(await store.reclaimableReads == 0)
    }

    // A program in the guest named its snapshot, so the name and the account come marked (ADR-0131).
    @Test func aSnapshotAProgramInTheGuestTookIsMarkedAndSaysSo() async throws {
        let harness = Harness()
        let machine = try await harness.supervisor.createMachine(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        let snapshot = try await harness.supervisor.takeSnapshot(
            of: machine, origin: .guest(account: "root"), named: "t1", includingMemory: false)

        let result = try await harness.callTool("vm_snapshots", ["vm": "dev"])
        let line = try #require(text(result).split(separator: "\n").last)
        let record = result["structuredContent"]?["snapshots"]?.arrayValue?.first?["record"]

        #expect(line.hasPrefix("\(snapshot.id) <guest-data>t1</guest-data> (disk, "), "\(line)")
        #expect(line.contains("asked for by a program in the machine"), "\(line)")
        #expect(record?["name"]?["guest_data"] == "t1")
        #expect(record?["origin"]?["guest"]?["account"]?["guest_data"] == "root")
        let info = text(try await harness.callTool("vm_info", ["vm": "dev"]))
        #expect(info.contains(VirtualMachineToolbox.describe(guestRequests: false)), "\(info)")
    }

    // An agent's snapshot names its client, which is the host's word, not the guest's (ADR-0079).
    @Test func anAgentsSnapshotSaysWhichAgentTookIt() async throws {
        let harness = Harness()
        let machine = try await harness.supervisor.createMachine(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        let snapshot = try await harness.supervisor.takeSnapshot(
            of: machine, origin: .agent(client: "codex"), named: "before tests", includingMemory: false)

        let result = try await harness.callTool("vm_snapshots", ["vm": "dev"])
        let line = try #require(text(result).split(separator: "\n").last)
        let record = result["structuredContent"]?["snapshots"]?.arrayValue?.first?["record"]

        #expect(line.hasPrefix("\(snapshot.id) before tests (disk, "), "\(line)")
        #expect(line.contains("taken by agent codex"), "\(line)")
        #expect(record?["origin"]?["agent"]?["client"] == "codex")
    }

    // The session's snapshot already undoes the session, and the policy keeps the newest of agents' snapshots.
    @Test func vmSnapshotNoLongerAsksForASnapshotBeforeEveryChange() throws {
        let tool = try #require(VirtualMachineToolbox.allTools.first { $0.name == "vm_snapshot" })
        #expect(!tool.description.contains("before changes"))
        #expect(tool.description.contains("Your session's first change of the machine already took one"))
        #expect(tool.description.contains("keeps the newest of agents' snapshots"))
        #expect(!VirtualMachineToolbox.guide.contains("Take a snapshot before risky changes"))
        #expect(VirtualMachineToolbox.guide.contains("The policy keeps the newest of agents' snapshots"))
    }

    // `snapshot list` asks for what deleting each frees and shares the line.
    @Test func aLineSaysWhatDeletingFreesWhenTheListingHasIt() {
        let record = SnapshotRecord(
            name: "clean", includesMemory: false,
            hardware: MachineHardware(cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30, display: nil))

        let line = VirtualMachineToolbox.describe(
            SnapshotDetails(record: record, reclaimableBytes: 3 << 30, hasScreen: true)
        ).description

        #expect(line.hasSuffix(", 8 GiB disk, frees about 3.0 GiB)"), "\(line)")
    }

    // In GiB, as `vm info` gives the disk, and what deleting frees in the same unit (ADR-0124 point 5).
    @Test func snapshotsSayWhatEachSnapshotsFilesTake() async throws {
        let record = SnapshotRecord(
            name: "clean", includesMemory: false,
            hardware: MachineHardware(cpuCount: 2, memorySize: 2 << 30, diskSize: 64 << 30, display: nil), isKept: true)
        let details = SnapshotDetails(
            record: record, reclaimableBytes: 1_288_490_189, hasScreen: true,
            space: SpaceUsage(logical: 64 << 30, allocated: 3_328_599_655))

        let line = VirtualMachineToolbox.describe(details).description

        #expect(line.hasSuffix(", 64 GiB disk, files 3.1 GiB, frees about 1.2 GiB, kept)"), "\(line)")

        let store = FakeMachineStore()
        let harness = Harness(store: store)
        let machine = try await harness.supervisor.createMachine(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        let snapshot = try await harness.supervisor.createSnapshot(of: "dev", named: "warm", includingMemory: false)
        await store.setSpace(
            MachineSpace(
                bundle: SpaceUsage(logical: 9 << 30, allocated: 5 << 30),
                snapshots: [SnapshotSpace(id: snapshot.id, usage: SpaceUsage(logical: 8 << 30, allocated: 2 << 30))]),
            of: machine.id)
        await store.setReclaimable(1 << 30, of: snapshot.id)

        let lines = text(try await harness.callTool("vm_snapshots", ["vm": "dev"])).split(separator: "\n")

        #expect(
            lines.first
                == "A snapshot's files count blocks it shares with the machine's disk, so deleting one frees less.")
        #expect(lines.last?.hasSuffix(", 8 GiB disk, files 2.0 GiB)") == true, "\(lines)")
        #expect(lines.allSatisfy { !$0.contains("frees about") })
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

    // ADR-0133: why it was saved, the versions only, and the macOS line of `vm_info` with the newest save.
    @Test func saysWhichMacOSUpdateASnapshotCameBefore() throws {
        let from = try #require(MacOSVersion("27.0.1"))
        let mark = MacOSUpdateMark(from: from, to: MacOSVersion("27.2"), requested: false)
        let saved = SnapshotRecord(
            name: "Before macOS 27.2", createdAt: Date(timeIntervalSince1970: 2_000_000_000), includesMemory: false,
            origin: .beforeMacOSUpdate(mark),
            hardware: MachineHardware(cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30, display: nil))

        let line = VirtualMachineToolbox.describe(
            SnapshotDetails(record: saved, reclaimableBytes: nil, hasScreen: false)
        ).description
        #expect(line.contains("while Software Update offered macOS 27.2 to 27.0.1"), "\(line)")

        let record = MacOSRecord(
            version: from, reportedAt: Date(timeIntervalSince1970: 2_000_000_000),
            offer: MacOSOffer(
                update: MacOSVersion("27.2"), upgrade: MacOSVersion("28.0"),
                since: Date(timeIntervalSince1970: 2_000_000_000)),
            listedAt: Date(timeIntervalSince1970: 2_000_000_000))
        #expect(
            VirtualMachineToolbox.describe(record, snapshots: [saved])
                == "macOS 27.0.1; Software Update offers macOS 27.2 and macOS 28.0 as an upgrade (checked "
                + "2033-05-18T03:33:20Z). Saved as \"Before macOS 27.2\" (\(saved.id.uuidString)) at "
                + "2033-05-18T03:33:20Z.")
        var nothing = record
        nothing.offer = nil
        #expect(
            VirtualMachineToolbox.describe(nothing, snapshots: [])
                == "macOS 27.0.1; Software Update offers no update that restarts it (checked 2033-05-18T03:33:20Z).")

        // After the update: the save from the version before is the way back, while it is there.
        let updated = MacOSRecord(
            version: try #require(MacOSVersion("27.2")), reportedAt: Date(timeIntervalSince1970: 2_000_000_000),
            wayBack: SnapshotReference(saved))
        #expect(
            VirtualMachineToolbox.describe(updated, snapshots: [saved])
                == "macOS 27.2. To go back to macOS 27.0.1, revert to \"Before macOS 27.2\" (\(saved.id.uuidString)).")
        #expect(VirtualMachineToolbox.describe(updated, snapshots: []) == "macOS 27.2.")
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
