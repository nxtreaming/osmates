import OSMatesApplication
import OSMatesDomain
import Testing

@testable import OSMatesHypervisor

@Suite struct MachineHoldsTests {
    static let first = "/Volumes/One/disk.img"
    static let second = "/Volumes/Two/data.img"

    @Test func releasesOnlyWhenEveryHoldIsGone() {
        var holds = MachineHolds()
        #expect(holds.allowsGuest)
        holds.holdForSnapshot()
        _ = holds.fill(Self.first)
        holds.releaseSnapshot()
        #expect(!holds.allowsGuest, "a snapshot does not release the hold for space")
        _ = holds.fill(Self.second)
        _ = holds.free(Self.first, at: 50)
        #expect(!holds.allowsGuest, "another disk is still full")
        _ = holds.free(Self.second, at: 60)
        #expect(holds.allowsGuest)
        #expect(holds.free(Self.second, at: 70) == nil)
        holds.releaseSnapshot()
        #expect(holds.allowsGuest)
    }

    @Test func releasesOnlyWhenThePersonAndTheHostLetGo() {
        var holds = MachineHolds()
        #expect(holds.holdForPerson() == .paused(.person))
        holds.holdForSnapshot()
        holds.releaseSnapshot()
        #expect(!holds.allowsGuest, "a snapshot leaves the person's pause")
        #expect(holds.fill(Self.first) == .paused(.volumeFull(path: Self.first)), "the host's reason comes first")
        #expect(holds.releasePerson(at: 10) == nil, "still held for room")
        #expect(!holds.allowsGuest)
        #expect(holds.free(Self.first, at: 20) == .resumed)
        #expect(holds.allowsGuest)
    }

    @Test func reportsThePersonsPauseOnceTheVolumeHasRoom() {
        var holds = MachineHolds()
        _ = holds.fill(Self.first)
        #expect(holds.holdForPerson() == nil)
        #expect(holds.free(Self.first, at: 10) == .paused(.person))
        #expect(holds.releasePerson(at: 20) == .resumed)
    }

    @Test func aPersonsHoldFreezesTime() {
        var holds = MachineHolds()
        _ = holds.holdForPerson()
        holds.guestStopped(at: 100)
        #expect(holds.frozenTicks(at: 160) == 60)
        _ = holds.releasePerson(at: 400)
        #expect(holds.frozenTicks == 300)
        // From the person's hold through a full volume's, to when neither holds.
        _ = holds.holdForPerson()
        holds.guestStopped(at: 1000)
        _ = holds.fill(Self.first)
        _ = holds.releasePerson(at: 1100)
        #expect(holds.frozenTicks == 300, "the volume still holds")
        _ = holds.free(Self.first, at: 1500)
        #expect(holds.frozenTicks == 800)
    }

    // The machine reports each change of the set of full disks in order, naming the one that filled first.
    @Test func reportsTwoFullDisksInTheOrderTheyChanged() {
        var holds = MachineHolds()
        #expect(holds.fill(Self.first) == .paused(.volumeFull(path: Self.first)))
        #expect(holds.fill(Self.second) == nil, "still paused for the first")
        #expect(holds.free(Self.first, at: 10) == .paused(.volumeFull(path: Self.second)))
        #expect(holds.fill(Self.first) == nil)
        #expect(holds.free(Self.first, at: 20) == nil, "the second filled first now")
        #expect(holds.free(Self.second, at: 30) == .resumed)
        #expect(holds.fullDisks.isEmpty)
    }

    @Test func freezesTimeForTheStorageHoldAndNotASnapshot() {
        var holds = MachineHolds()
        _ = holds.fill(Self.first)
        holds.guestStopped(at: 100)
        _ = holds.free(Self.first, at: 150)
        #expect(holds.frozenTicks == 50)
        holds.holdForSnapshot()
        holds.guestStopped(at: 200)
        holds.releaseSnapshot()
        #expect(holds.frozenTicks == 50)
        // Overlapping holds: from when the guest stopped under the first full disk to when the last has room.
        _ = holds.fill(Self.first)
        holds.guestStopped(at: 400)
        holds.holdForSnapshot()
        _ = holds.fill(Self.second)
        holds.guestStopped(at: 420)
        _ = holds.free(Self.first, at: 430)
        holds.releaseSnapshot()
        #expect(holds.frozenTicks == 50, "nothing until the last disk has room")
        _ = holds.free(Self.second, at: 500)
        #expect(holds.frozenTicks == 150)
    }

    @Test func countsTheHoldUnderWay() {
        var holds = MachineHolds()
        _ = holds.fill(Self.first)
        #expect(holds.frozenTicks(at: 90) == 0, "a vCPU is still in the guest")
        holds.guestStopped(at: 100)
        #expect(holds.frozenTicks(at: 130) == 30)
        _ = holds.free(Self.first, at: 150)
        #expect(holds.frozenTicks(at: 400) == 50)
        holds.holdForSnapshot()
        holds.guestStopped(at: 500)
        #expect(holds.frozenTicks(at: 600) == 50)
    }

    // A vCPU still in the guest reads a counter that runs on, so the freeze starts once the last has left.
    @Test func freezesTimeFromWhenTheGuestStopped() {
        var holds = MachineHolds()
        holds.guestStopped(at: 5)
        _ = holds.fill(Self.first)
        _ = holds.free(Self.first, at: 20)
        #expect(holds.frozenTicks == 0, "released before every vCPU had left")
        _ = holds.fill(Self.first)
        holds.guestStopped(at: 130)
        _ = holds.free(Self.first, at: 150)
        #expect(holds.frozenTicks == 20)
    }
}
