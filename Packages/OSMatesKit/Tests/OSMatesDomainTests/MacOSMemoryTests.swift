import Foundation
import OSMatesDomain
import Testing

// ADR-0177: less than half of a macOS machine's memory, as its agent reads hw.memsize_usable, is Apple's bug after an
// update inside the guest; the words say how much the guest can use and the two ways out.
@Suite struct MacOSMemoryTests {
    static let eight: UInt64 = 8 << 30
    // What Apple's bug leaves.
    static let bug: UInt64 = 1_879_048_192

    @Test func lessThanHalfIsShort() throws {
        let short = try #require(MacOSMemoryShortfall(usable: Self.bug, configured: Self.eight))
        #expect(short.usable == Self.bug && short.configured == Self.eight)
        #expect(MacOSMemoryShortfall(usable: (4 << 30) - 1, configured: Self.eight) != nil)
    }

    // A macOS 27 guest reports somewhat less than its machine has.
    @Test(arguments: [UInt64(4 << 30), 7_516_192_768, 8 << 30, 16 << 30])
    func halfOrMoreIsNot(usable: UInt64) {
        #expect(MacOSMemoryShortfall(usable: usable, configured: Self.eight) == nil)
    }

    @Test func nothingOrZeroSaysNothing() {
        #expect(MacOSMemoryShortfall(usable: nil, configured: Self.eight) == nil)
        #expect(MacOSMemoryShortfall(usable: 0, configured: Self.eight) == nil)
        #expect(MacOSMemoryShortfall(usable: Self.bug, configured: 0) == nil)
    }

    @Test func saysTheAmountsAppleAndTheWaysOut() throws {
        let short = try #require(MacOSMemoryShortfall(usable: Self.bug, configured: Self.eight))
        let back = SnapshotReference(
            id: try #require(UUID(uuidString: "6F0F1E2D-3C4B-4A59-8877-665544332211")), name: "Before macOS 15.8.1")
        #expect(
            short.text(machine: "mac", wayBack: back)
                == "macOS in mac can use only 1.8 GiB of its 8 GiB of memory. This is Apple's bug after a macOS update "
                + "inside the machine. Revert to snapshot \"Before macOS 15.8.1\" "
                + "(6F0F1E2D-3C4B-4A59-8877-665544332211), or make a new machine from a restore image (IPSW).")
        #expect(
            short.wayOut(wayBack: nil)
                == "This is Apple's bug after a macOS update inside the machine. Revert to a snapshot from before the "
                + "update, or make a new machine from a restore image (IPSW).")
    }

    // The record's way back, else the newest save before an update of another version than the running one.
    @Test func theWayBackIsASaveFromBeforeTheUpdate() throws {
        let hardware = MachineHardware(cpuCount: 4, memorySize: Self.eight, diskSize: 64 << 30, display: nil)
        func save(from: String, at seconds: TimeInterval) throws -> SnapshotRecord {
            let mark = MacOSUpdateMark(
                from: try #require(MacOSVersion(from)), to: try #require(MacOSVersion("15.8.1")),
                requested: false)
            return SnapshotRecord(
                name: mark.snapshotName, createdAt: Date(timeIntervalSince1970: seconds), includesMemory: false,
                origin: .beforeMacOSUpdate(mark), hardware: hardware)
        }
        let older = try save(from: "15.6", at: 1_000)
        let newer = try save(from: "15.6.1", at: 2_000)
        let after = try save(from: "15.8.1", at: 3_000)
        let manual = SnapshotRecord(
            name: "clean", createdAt: Date(timeIntervalSince1970: 4_000), includesMemory: false, hardware: hardware)
        let snapshots = [older, newer, after, manual]
        let running = MacOSRecord(version: try #require(MacOSVersion("15.8.1")), reportedAt: .now)

        #expect(MacOSMemoryShortfall.wayBack(running, in: snapshots) == SnapshotReference(newer))
        var kept = running
        kept.wayBack = SnapshotReference(older)
        #expect(MacOSMemoryShortfall.wayBack(kept, in: snapshots) == SnapshotReference(older))
        kept.wayBack = SnapshotReference(id: UUID(), name: "Before macOS 15.8.1")
        #expect(MacOSMemoryShortfall.wayBack(kept, in: snapshots) == SnapshotReference(newer), "a deleted way back")
        #expect(MacOSMemoryShortfall.wayBack(running, in: [after, manual]) == nil)
    }

    @Test func anEventSaysItAndRoundTrips() throws {
        let short = try #require(MacOSMemoryShortfall(usable: Self.bug, configured: Self.eight))
        let event = VirtualMachineEvent.Kind.macOSMemoryShort(short)
        #expect(
            event.description
                == "macOS can use only 1.8 GiB of its 8 GiB of memory, Apple's bug after a macOS update inside the "
                + "machine: revert to a snapshot from before the update, or make a new machine from a restore image "
                + "(IPSW)")
        #expect(event.audited == nil)
        let recorded = VirtualMachineEvent(sequence: 3, machine: VirtualMachineID(), name: "mac", kind: event)
        let data = try JSONEncoder().encode(recorded)
        #expect(try JSONDecoder().decode(VirtualMachineEvent.self, from: data) == recorded)
        #expect(String(decoding: data, as: UTF8.self).contains("\"macOSMemoryShort\""))
    }
}
