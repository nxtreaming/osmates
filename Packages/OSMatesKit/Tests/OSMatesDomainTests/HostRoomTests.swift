import OSMatesDomain
import Testing

// The room a Virtualization.framework machine keeps on its volume (ADR-0073).
@Suite struct HostRoomTests {
    @Test func keepsFourGibibytesAndRunsAtSix() {
        #expect(HostRoom.reserve == 4 << 30)
        #expect(HostRoom.toRun == 6 << 30)
        #expect(HostRoom.lastResort == 512 << 20)
    }

    // A machine writes 10 GiB before it pauses; the warning goes 2 GiB above its mark (ADR-0110 point 7).
    @Test func warnsUnderFourteenAndClearsAtSixteen() {
        #expect(HostRoom.warning == HostRoom.reserve + (10 << 30))
        #expect(HostRoom.warning == 14 << 30)
        #expect(HostRoom.warningCleared == HostRoom.warning + HostRoom.margin)
        #expect(HostRoom.warningCleared == 16 << 30)
        #expect(HostRoom.roomCheck == .seconds(15))
    }
}

@Suite struct VolumeWatchTests {
    static let gibibyte: UInt64 = 1 << 30
    let start = ContinuousClock.now

    func at(_ seconds: Double) -> ContinuousClock.Instant {
        start + .milliseconds(Int(seconds * 1000))
    }

    func gib(_ value: Double) -> UInt64 {
        UInt64(value * Double(Self.gibibyte))
    }

    // Each reading 2.5 s after the last: no fall in the window, so the base alone counts.
    @Test func pausesUnderTheReserve() {
        var watch = VolumeWatch()
        #expect(watch.observe(gib(10), at: at(0)) == nil)
        #expect(watch.observe(gib(6), at: at(2.5)) == nil)
        #expect(watch.observe(gib(3.9), at: at(5)) == .low)
        #expect(watch.isLow)
        #expect(watch.resumesAt == 6 << 30)
    }

    @Test func pausesEarlierWhenTheVolumeFallsFast() {
        var watch = VolumeWatch()
        #expect(watch.observe(gib(9), at: at(0)) == nil)
        #expect(watch.reserve(at: at(0)) == 4 << 30)
        #expect(watch.observe(gib(5.5), at: at(1)) == .low)
        #expect(watch.resumesAt == 6 << 30)
        #expect(watch.reserve(at: at(1)) == 7 << 30, "twice the 3.5 GiB it lost")
    }

    // Another writer takes 3.5 GiB at 3 GB/s from 10 GiB and stops at 6.5 GiB.
    @Test func resumesOnceAFastWriterStops() {
        var watch = VolumeWatch()
        var time = 0.0
        var lowAt: Double?
        for available in [10, 9.25, 8.5, 7.75, 7.0, 6.5] {
            if watch.observe(gib(available), at: at(time)) != nil, lowAt == nil {
                lowAt = available
            }
            time += 0.25
        }
        #expect(lowAt == 6.5, "low near 7 GiB, as the volume falls")
        let stopped = time - 0.25
        var roomyAt: Double?
        while time < 20, roomyAt == nil {
            if watch.observe(gib(6.5), at: at(time)) == .roomy {
                roomyAt = time
            }
            time += 0.25
        }
        let after = (roomyAt ?? 20) - stopped
        #expect(after >= 4 && after <= 5, "roomy \(after) s after the writer stopped")
    }

    @Test func staysLowWhileTheVolumeFallsFast() {
        var watch = VolumeWatch()
        var available = gib(9)
        var changes: [VolumeWatch.Change] = []
        for step in 0..<12 {
            if let change = watch.observe(available, at: at(Double(step) * 0.25)) {
                changes.append(change)
            }
            available -= gib(0.5)
        }
        #expect(changes == [.low])
    }

    @Test func followsANewBase() {
        var watch = VolumeWatch()
        #expect(watch.observe(gib(10), at: at(0)) == nil)
        #expect(watch.setBase(20 << 30, at: at(0.25)) == .low)
        #expect(watch.resumesAt == 22 << 30)
        #expect(watch.setBase(4 << 30, at: at(0.5)) == .low, "a new mark is a new pause")
        #expect(watch.resumesAt == 6 << 30)
        var roomyAt: Double?
        var time = 0.5
        while time < 10, roomyAt == nil {
            if watch.observe(gib(10), at: at(time)) == .roomy {
                roomyAt = time
            }
            time += 0.25
        }
        #expect(roomyAt == 3.5)
    }

    @Test func resumesAfterThreeSecondsAtTheMark() {
        var watch = VolumeWatch()
        _ = watch.observe(gib(3), at: at(0))
        var time = 3.0
        while time < 5.75 {
            #expect(watch.observe(gib(6), at: at(time)) == nil, "at \(time) s")
            time += 0.25
        }
        #expect(watch.observe(gib(6), at: at(6)) == .roomy)
        #expect(!watch.isLow)
    }

    @Test func aDipRestartsTheWait() {
        var watch = VolumeWatch()
        _ = watch.observe(gib(3), at: at(0))
        #expect(watch.observe(gib(8), at: at(3)) == nil)
        #expect(watch.observe(gib(8), at: at(5)) == nil)
        #expect(watch.observe(gib(5.9), at: at(5.5)) == nil, "under the mark")
        #expect(watch.observe(gib(8), at: at(8)) == nil)
        #expect(watch.observe(gib(8), at: at(10.75)) == nil)
        #expect(watch.observe(gib(8), at: at(11)) == .roomy)
    }

    @Test func ignoresSamplesOlderThanTwoSeconds() {
        var watch = VolumeWatch()
        _ = watch.observe(gib(20), at: at(0))
        #expect(watch.reserve(at: at(0)) == 4 << 30)
        #expect(watch.observe(gib(5), at: at(2.25)) == nil, "the 20 GiB is out of the window")
        #expect(watch.reserve(at: at(2.25)) == 4 << 30)
    }

    @Test func holdsAgainWhileLifted() {
        #expect(!VolumeWatch.holdsAgainWhileLifted(512 << 20, fallInLastSecond: 0))
        #expect(VolumeWatch.holdsAgainWhileLifted(511 << 20, fallInLastSecond: 0))
        #expect(VolumeWatch.holdsAgainWhileLifted(gib(1.5), fallInLastSecond: 1 << 30))
        #expect(!VolumeWatch.holdsAgainWhileLifted(gib(2.5), fallInLastSecond: 1 << 30))
    }

    @Test func measuresTheFallInASpan() {
        var watch = VolumeWatch()
        _ = watch.observe(gib(8), at: at(0))
        _ = watch.observe(gib(7), at: at(0.5))
        _ = watch.observe(gib(6), at: at(1.25))
        #expect(watch.fall(within: .seconds(1), at: at(1.25)) == 1 << 30)
        #expect(watch.fall(within: .seconds(2), at: at(1.25)) == 2 << 30)
    }
}

// The room a snapshot programs in the guest or an agent ask for needs (ADR-0131, ADR-0079).
struct SnapshotRoomTests {
    @Test func refusedWhenFreeLessAllocatedIsUnderTheFloor() throws {
        let floor = HostRoom.toRun
        let room = SnapshotRoom(free: floor + (28 << 30) - 1, allocated: 28 << 30)
        let refusal = try #require(room.refusal(of: "dev", by: .programs))
        #expect(
            refusal.contains("A snapshot that programs in dev ask for needs room for dev's disk as it is now (28 GiB)"))
        #expect(refusal.contains("The Mac has "))
        #expect(SnapshotRoom(free: floor + (28 << 30), allocated: 28 << 30).refusal(of: "dev", by: .programs) == nil)
    }

    @Test func memoryAddsTheMemoryFile() throws {
        let memory = SavedStateFiles.spaceNeeded(forMemory: 8 << 30)
        let room = SnapshotRoom(free: HostRoom.toRun + (10 << 30), allocated: 2 << 30, memory: memory)
        let refusal = try #require(room.refusal(of: "dev", by: .programs))
        #expect(refusal.contains("and its memory (9 GiB)"))
        let without = SnapshotRoom(free: HostRoom.toRun + (10 << 30), allocated: 2 << 30)
        #expect(without.refusal(of: "dev", by: .programs) == nil)
    }

    @Test func anAgentsRefusalSaysAnAgentAskedAndWhy() throws {
        let room = SnapshotRoom(free: 44 << 30, allocated: 40 << 30)
        let refusal = try #require(room.refusal(of: "dev", by: .agent))
        #expect(
            refusal
                == "The Mac has 44 GiB free. A snapshot of dev that an agent asks for needs room for dev's disk as it is "
                + "now (40 GiB) beside the 6 GiB that starts need, so OSMates did not take it.")
    }
}
