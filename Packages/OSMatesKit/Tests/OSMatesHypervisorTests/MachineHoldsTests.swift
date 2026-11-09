import Darwin
import OSMatesApplication
import OSMatesDomain
import Testing

@testable import OSMatesHypervisor
@testable import OSMatesTPM

@Suite struct MachineHoldsTests {
    static let first = "/Volumes/One/disk.img"
    static let second = "/Volumes/Two/data.img"

    @Test func releasesOnlyWhenEveryHoldIsGone() {
        var holds = MachineHolds()
        #expect(holds.allowsGuest)
        holds.holdForSnapshot()
        _ = holds.stall(Self.first, reason: .volumeFull(path: Self.first))
        holds.releaseSnapshot(at: 40)
        #expect(!holds.allowsGuest, "a snapshot does not release the hold for space")
        _ = holds.stall(Self.second, reason: .volumeFull(path: Self.second))
        _ = holds.free(Self.first, at: 50)
        #expect(!holds.allowsGuest, "another disk is still full")
        _ = holds.free(Self.second, at: 60)
        #expect(holds.allowsGuest)
        #expect(holds.free(Self.second, at: 70) == nil)
        holds.releaseSnapshot(at: 80)
        #expect(holds.allowsGuest)
    }

    @Test func releasesOnlyWhenThePersonAndTheHostLetGo() {
        var holds = MachineHolds()
        #expect(holds.holdForPerson() == .paused(.person))
        holds.holdForSnapshot()
        holds.releaseSnapshot(at: 5)
        #expect(!holds.allowsGuest, "a snapshot leaves the person's pause")
        #expect(
            holds.stall(Self.first, reason: .volumeFull(path: Self.first)) == .paused(.volumeFull(path: Self.first)),
            "the host's reason comes first")
        #expect(holds.releasePerson(at: 10) == nil, "still held for room")
        #expect(!holds.allowsGuest)
        #expect(holds.free(Self.first, at: 20) == .resumed)
        #expect(holds.allowsGuest)
    }

    @Test func reportsThePersonsPauseOnceTheVolumeHasRoom() {
        var holds = MachineHolds()
        _ = holds.stall(Self.first, reason: .volumeFull(path: Self.first))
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
        _ = holds.stall(Self.first, reason: .volumeFull(path: Self.first))
        _ = holds.releasePerson(at: 1100)
        #expect(holds.frozenTicks == 300, "the volume still holds")
        _ = holds.free(Self.first, at: 1500)
        #expect(holds.frozenTicks == 800)
    }

    // ADR-0059: a remote wakeup's 5 ms count on this counter, so a check during a hold finds it exactly where it was.
    @Test func standsTheGuestsCounterStillDuringAHold() {
        var holds = MachineHolds()
        #expect(holds.guestTicks(at: 100) == 100)
        _ = holds.holdForPerson()
        holds.guestStopped(at: 100)
        #expect(holds.guestTicks(at: 130) == 100)
        #expect(holds.guestTicks(at: 977) == 100)
        _ = holds.releasePerson(at: 1000)
        #expect(holds.guestTicks(at: 1000) == 100)
        #expect(holds.guestTicks(at: 1050) == 150)
    }

    // The machine reports each change of the stores that wait in order, naming the one that began first.
    @Test func reportsTwoFullDisksInTheOrderTheyChanged() {
        var holds = MachineHolds()
        #expect(
            holds.stall(Self.first, reason: .volumeFull(path: Self.first)) == .paused(.volumeFull(path: Self.first)))
        #expect(holds.stall(Self.second, reason: .volumeFull(path: Self.second)) == nil, "still paused for the first")
        #expect(holds.free(Self.first, at: 10) == .paused(.volumeFull(path: Self.second)))
        #expect(holds.stall(Self.first, reason: .volumeFull(path: Self.first)) == nil)
        #expect(holds.free(Self.first, at: 20) == nil, "the second filled first now")
        #expect(holds.free(Self.second, at: 30) == .resumed)
        #expect(holds.stalls.isEmpty)
    }

    // ADR-0053: the snapshot's hold stands the counter still too, and is no reason to report.
    @Test func freezesTheCounterForASnapshot() {
        var holds = MachineHolds()
        holds.holdForSnapshot()
        #expect(!holds.allowsGuest)
        #expect(holds.frozenTicks(at: 90) == 0, "a vCPU is still in the guest")
        holds.guestStopped(at: 100)
        #expect(holds.frozenTicks(at: 160) == 60)
        #expect(holds.reason == nil)
    }

    @Test func addsTheSnapshotsFrozenTicksOnRelease() {
        var holds = MachineHolds()
        holds.holdForSnapshot()
        holds.guestStopped(at: 100)
        holds.releaseSnapshot(at: 400)
        #expect(holds.frozenTicks == 300)
        #expect(holds.allowsGuest)
        // Released before the last vCPU left: the counter never stopped.
        holds.holdForSnapshot()
        holds.releaseSnapshot(at: 500)
        #expect(holds.frozenTicks == 300)
    }

    @Test func notesWhenTheLastHoldThatStoppedTheGuestEnded() {
        var holds = MachineHolds()
        #expect(holds.lastHoldEnd == nil)
        holds.holdForSnapshot()
        holds.releaseSnapshot(at: 50)
        #expect(holds.lastHoldEnd == nil, "the guest never stopped")
        holds.holdForSnapshot()
        holds.guestStopped(at: 100)
        _ = holds.holdForPerson()
        holds.releaseSnapshot(at: 400)
        #expect(holds.lastHoldEnd == nil, "the person's pause still holds")
        _ = holds.releasePerson(at: 600)
        #expect(holds.lastHoldEnd == 600)
    }

    @Test func keepsTheCounterFrozenWhenASnapshotEndsDuringAFullVolume() {
        var holds = MachineHolds()
        _ = holds.stall(Self.first, reason: .volumeFull(path: Self.first))
        holds.guestStopped(at: 100)
        _ = holds.free(Self.first, at: 150)
        #expect(holds.frozenTicks == 50)
        // Overlapping holds: from when the guest stopped for the snapshot to when the last disk has room.
        holds.holdForSnapshot()
        holds.guestStopped(at: 400)
        #expect(
            holds.stall(Self.second, reason: .volumeFull(path: Self.second)) == .paused(.volumeFull(path: Self.second)))
        holds.releaseSnapshot(at: 430)
        #expect(holds.frozenTicks == 50, "the volume still holds")
        #expect(!holds.allowsGuest)
        _ = holds.free(Self.second, at: 500)
        #expect(holds.frozenTicks == 150)
    }

    @Test func keepsItFrozenWhenTheSnapshotEndsDuringThePersonsPause() {
        var holds = MachineHolds()
        _ = holds.holdForPerson()
        holds.guestStopped(at: 100)
        holds.holdForSnapshot()
        holds.releaseSnapshot(at: 200)
        #expect(holds.frozenTicks == 0)
        #expect(holds.frozenTicks(at: 250) == 150)
        #expect(holds.releasePerson(at: 300) == .resumed)
        #expect(holds.frozenTicks == 200)
    }

    @Test func countsTheHoldUnderWay() {
        var holds = MachineHolds()
        _ = holds.stall(Self.first, reason: .volumeFull(path: Self.first))
        #expect(holds.frozenTicks(at: 90) == 0, "a vCPU is still in the guest")
        holds.guestStopped(at: 100)
        #expect(holds.frozenTicks(at: 130) == 30)
        _ = holds.free(Self.first, at: 150)
        #expect(holds.frozenTicks(at: 400) == 50)
        holds.holdForSnapshot()
        holds.guestStopped(at: 500)
        #expect(holds.frozenTicks(at: 600) == 150)
    }

    // A vCPU still in the guest reads a counter that runs on, so the freeze starts once the last has left.
    @Test func freezesTimeFromWhenTheGuestStopped() {
        var holds = MachineHolds()
        holds.guestStopped(at: 5)
        _ = holds.stall(Self.first, reason: .volumeFull(path: Self.first))
        _ = holds.free(Self.first, at: 20)
        #expect(holds.frozenTicks == 0, "released before every vCPU had left")
        _ = holds.stall(Self.first, reason: .volumeFull(path: Self.first))
        holds.guestStopped(at: 130)
        _ = holds.free(Self.first, at: 150)
        #expect(holds.frozenTicks == 20)
    }

    // A TPM state that cannot be saved holds the machine as a full disk does, with its own reason (ADR-0051).
    @Test func holdsForTheTPMsStateAsForADisk() {
        let tpm = PauseReason.tpmStateUnsaved(path: "/m/tpm/tpm2-00.permall", reason: "Permission denied")
        var holds = MachineHolds()
        #expect(holds.stall("tpm", reason: tpm) == .paused(tpm))
        #expect(holds.stall(Self.first, reason: .volumeFull(path: Self.first)) == nil)
        #expect(holds.stall("tpm", reason: tpm) == nil, "one stall for the TPM")
        #expect(holds.free("tpm", at: 10) == .paused(.volumeFull(path: Self.first)))
        #expect(holds.stalls.first?.reason.cause == "the volume holding \(Self.first) is full")
        #expect(holds.free(Self.first, at: 20) == .resumed)
        #expect(
            tpm.description == "the TPM cannot save its state to /m/tpm/tpm2-00.permall: Permission denied; "
                + "the machine continues once it can")
    }

    // A TPM save that fails during a snapshot's hold holds the machine on after it, with the guest's counter still
    // standing from when the snapshot stopped it (ADR-0051, ADR-0053).
    @Test func keepsTheCounterFrozenWhenASnapshotEndsDuringATPMStall() {
        let tpm = PauseReason.tpmStateUnsaved(path: "/m/tpm/tpm2-00.permall", reason: "Permission denied")
        var holds = MachineHolds()
        holds.holdForSnapshot()
        holds.guestStopped(at: 100)
        #expect(holds.stall("tpm", reason: tpm) == .paused(tpm))
        holds.releaseSnapshot(at: 150)
        #expect(!holds.allowsGuest && holds.reason == tpm)
        #expect(holds.frozenTicks == 0 && holds.frozenTicks(at: 180) == 80)
        #expect(holds.free("tpm", at: 200) == .resumed)
        #expect(holds.frozenTicks == 100 && holds.allowsGuest)
    }

    @Test func holdsAFailedTPMSaveForRoomOrForItsOwnReason() {
        let path = "/m/tpm/tpm2-00.permall"
        #expect(TPM.SaveFailure(path: path, code: ENOSPC).pauseReason == .volumeFull(path: path))
        #expect(TPM.SaveFailure(path: path, code: EDQUOT).pauseReason == .volumeFull(path: path))
        #expect(
            TPM.SaveFailure(path: path, code: EACCES).pauseReason
                == .tpmStateUnsaved(path: path, reason: "Permission denied"))
    }

    // MARK: - The Mac's sleep (ADR-0109)

    @Test func freezesTheCounterWhileTheMacSleeps() {
        var holds = MachineHolds()
        #expect(holds.holdForSleep() == .paused(.hostAsleep))
        holds.guestStopped(at: 100)
        #expect(!holds.allowsGuest)
        #expect(holds.frozenTicks(at: 400) == 300)
        #expect(holds.releaseSleep(at: 400) == .resumed)
        #expect(holds.frozenTicks == 300 && holds.allowsGuest)
    }

    @Test func reportsWhatOutlastsTheMacsSleep() {
        var holds = MachineHolds()
        _ = holds.holdForPerson()
        #expect(holds.holdForSleep() == nil && holds.reason == .person, "the person's pause comes first")
        #expect(holds.releaseSleep(at: 10) == nil && holds.reason == .person)
        _ = holds.releasePerson(at: 20)

        let full = PauseReason.volumeFull(path: Self.first)
        _ = holds.holdForSleep()
        #expect(holds.stall(Self.first, reason: full) == .paused(full))
        #expect(holds.free(Self.first, at: 30) == .paused(.hostAsleep))
        #expect(holds.releaseSleep(at: 40) == .resumed)
    }

    @Test func takesTheMacsSleepOnce() {
        var holds = MachineHolds()
        #expect(holds.holdForSleep() == .paused(.hostAsleep))
        #expect(holds.holdForSleep() == nil)
        #expect(holds.releaseSleep(at: 10) == .resumed)
        #expect(holds.allowsGuest)
    }
}
