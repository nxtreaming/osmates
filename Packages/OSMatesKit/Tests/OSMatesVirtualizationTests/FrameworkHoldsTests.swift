import OSMatesApplication
import OSMatesDomain
import Testing

@testable import OSMatesVirtualization

// What holds a Virtualization.framework machine, and the reason it reports (ADR-0073).
@Suite struct FrameworkHoldsTests {
    let room = PauseReason.volumeLow(path: "/v/disk.img", resumesAt: 6 << 30)
    let start = SuspendingClock.now

    @Test func pausesForRoom() {
        var holds = FrameworkHolds()
        holds.setRoom(room)
        #expect(holds.wantsPaused)
        #expect(holds.report() == .paused(room))
        #expect(holds.report() == nil, "once")
    }

    @Test func roomOutranksThePerson() {
        var holds = FrameworkHolds()
        holds.holdForPerson()
        #expect(holds.report() == .paused(.person))
        holds.setRoom(room)
        #expect(holds.wantsPaused)
        #expect(holds.report() == .paused(room))
        holds.setRoom(nil)
        #expect(holds.wantsPaused, "the person's pause stays")
        #expect(holds.report() == .paused(.person))
    }

    @Test func aSnapshotIsNoReason() {
        var holds = FrameworkHolds()
        holds.beginSnapshot()
        #expect(holds.wantsPaused)
        #expect(holds.report() == nil)
        holds.setRoom(room)
        holds.endSnapshot()
        #expect(holds.wantsPaused, "a snapshot that ends under the room's hold does not resume")
        #expect(holds.report() == .paused(room))
    }

    @Test func liftsForTheGuestsShutdownUntilItsTime() {
        var holds = FrameworkHolds()
        holds.holdForPerson()
        holds.setRoom(room)
        _ = holds.report()
        holds.liftForShutdown(until: start + .seconds(120))
        #expect(!holds.wantsPaused)
        #expect(holds.report() == .resumed)
        #expect(!holds.isPausedByPerson, "the person's pause ended with the lift")
        let early = holds.expireLift(at: start + .seconds(119))
        #expect(!early && !holds.wantsPaused)
        let atItsEnd = holds.expireLift(at: start + .seconds(120))
        #expect(atItsEnd)
        #expect(holds.wantsPaused, "its time passed while the volume is still low")
        #expect(holds.report() == .paused(room))
        let again = holds.expireLift(at: start + .seconds(121))
        #expect(!again, "once")
    }

    @Test func holdsAgainWhenTheVolumeRunsOutDuringTheShutdown() {
        var holds = FrameworkHolds()
        holds.setRoom(room)
        _ = holds.report()
        holds.liftForShutdown(until: start + .seconds(120))
        #expect(holds.report() == .resumed)
        holds.endLift()
        #expect(holds.wantsPaused)
        #expect(holds.report() == .paused(room))
        let expired = holds.expireLift(at: start + .seconds(120))
        #expect(!expired, "the lift's timer finds nothing to end")
    }

    // The window's Shut Down leaves the machine running for 2 minutes; the person may pause it meanwhile.
    @Test func aPersonsPauseEndsTheLift() {
        var holds = FrameworkHolds()
        holds.setRoom(room)
        _ = holds.report()
        holds.liftForShutdown(until: start + .seconds(120))
        #expect(holds.report() == .resumed)
        holds.holdForPerson()
        #expect(!holds.isLiftedForShutdown)
        #expect(holds.wantsPaused)
        #expect(holds.report() == .paused(room), "the volume's hold outranks the person's")
    }

    @Test func endsALiftOnceTheVolumeHasRoom() {
        var holds = FrameworkHolds()
        holds.setRoom(room)
        holds.liftForShutdown(until: start + .seconds(120))
        holds.setRoom(nil)
        #expect(!holds.isLiftedForShutdown)
        let expired = holds.expireLift(at: start + .seconds(120))
        #expect(!expired && !holds.wantsPaused)
    }
}
