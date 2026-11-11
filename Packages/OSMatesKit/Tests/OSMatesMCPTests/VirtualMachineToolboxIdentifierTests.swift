import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesMCP
import OSMatesTesting
import Testing

// ADR-0176: vm_clone keeps a macOS source's machine identifier with keep_identifier, and says that only one machine
// with it runs at a time, in place of the note that iCloud may ask; vm_info says it of such a clone. ADR-0177: vm_info
// says how much memory a macOS guest can use when its agent says less than half, with the way back.
extension VirtualMachineToolboxTests {
    static let copy =
        "mac2 keeps the machine identifier of mac, so only one machine with it runs at a time. A second copy running at "
        + "once would get a new identity, and iCloud in it would ask the person to sign in again."

    @Test func aCloneThatKeepsTheIdentifierSaysOnlyOneRuns() async throws {
        let store = FakeMachineStore()
        let source = Self.macOS(version: "27.0.1")
        try await store.update(source)
        store.setMachineIdentifier(Data([1, 2, 3]), of: source.id)
        let harness = Harness(store: store)

        let result = try await harness.callTool(
            "vm_clone", ["source": "mac", "name": "mac2", "keep_identifier": true])

        let said = text(result)
        #expect(result["isError"] != true, "\(said)")
        #expect(
            said.hasPrefix("Cloned mac as mac2, with a new MAC address and the machine identifier of mac."), "\(said)")
        #expect(said.hasSuffix(Self.copy), "\(said)")
        #expect(!said.contains("may ask"))
        #expect(result["structuredContent"]?["origin"]?["keptIdentifier"] == true)
        let clone = try await harness.supervisor.info(of: "mac2")
        #expect(store.machineIdentifier(of: clone.status.id) == Data([1, 2, 3]))
    }

    @Test func aCloneOfAMachineWithoutOneIsRefused() async throws {
        let store = FakeMachineStore()
        try await store.update(Self.macOS(version: "27.0.1"))
        let harness = Harness(store: store)

        let result = try await harness.callTool(
            "vm_clone", ["source": "mac", "name": "mac2", "keep_identifier": true])

        #expect(result["isError"] == true)
        #expect(result["structuredContent"]?["error"]?["code"] == "identifierNotKept", "\(result)")
        #expect(text(result).contains("mac has no machine identifier yet"))
    }

    @Test func vmInfoSaysAKeptIdentifier() {
        var clone = Self.macOS(version: "27.0.1")
        clone.name = "mac2"
        clone.origin = MachineOrigin(machine: VirtualMachineID(), name: "mac", keptIdentifier: true)
        let info = MachineInfo(
            status: VirtualMachineStatus(id: clone.id, name: "mac2", state: .stopped), configuration: clone)

        let agent = VirtualMachineToolbox.describe(info).description
        let person = VirtualMachineToolbox.describe(info, namesMacDevices: true).description

        #expect(agent.contains("Cloned from mac.\n" + Self.copy), "\(agent)")
        #expect(person.contains(Self.copy.replacingOccurrences(of: "the person", with: "you")), "\(person)")
    }

    func running(_ machine: MachineConfiguration, usable: UInt64?, snapshots: [SnapshotRecord] = []) -> MachineInfo {
        MachineInfo(
            status: VirtualMachineStatus(id: machine.id, name: machine.name, state: .running), configuration: machine,
            agent: GuestAgentStatus(
                guest: FakeGuestAgent.info,
                session: GuestSessionState(isGraphical: true, user: "ana", usableMemory: usable)),
            snapshots: snapshots)
    }

    @Test func vmInfoSaysAGuestShortOfMemoryAndTheWayBack() throws {
        var mac = Self.macOS(version: "15.6.1")
        let mark = MacOSUpdateMark(
            from: try #require(MacOSVersion("15.6.1")), to: try #require(MacOSVersion("15.8.1")), requested: true)
        let before = SnapshotRecord(
            name: mark.snapshotName, includesMemory: false, origin: .beforeMacOSUpdate(mark), hardware: mac.hardware)
        mac.macOS = MacOSRecord(
            version: try #require(MacOSVersion("15.8.1")), reportedAt: .now, wayBack: SnapshotReference(before))

        let short = VirtualMachineToolbox.describe(running(mac, usable: 1_879_048_192, snapshots: [before]))
            .description

        #expect(
            short.contains(
                "macOS in mac can use only 1.8 GiB of its 8 GiB of memory. This is Apple's bug after a macOS update "
                    + "inside the machine. Revert to snapshot \"Before macOS 15.8.1\" (\(before.id.uuidString)), or "
                    + "make a new machine from a restore image (IPSW)."), "\(short)")
        for usable in [UInt64(7_516_192_768), nil] {
            #expect(!VirtualMachineToolbox.describe(running(mac, usable: usable)).description.contains("can use only"))
        }
        var linux = mac
        linux.operatingSystem = .linux
        #expect(!VirtualMachineToolbox.describe(running(linux, usable: 1_879_048_192)).description.contains("can use"))
    }
}
