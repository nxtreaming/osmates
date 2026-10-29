import Testing

@testable import OSMatesVirtualization

// The time a Virtualization.framework machine stood paused, which its agent's deadlines leave out (ADR-0053), on the
// suspending clock, as the channel counts (ADR-0109).
@Suite struct PausedTimeTests {
    let start = SuspendingClock.now

    @Test func countsAPauseFromItsStartToTheResumesEnd() {
        var time = PausedTime()
        time.paused(at: start)
        #expect(time.held(at: start + .seconds(3)) == .seconds(3), "while it lasts")
        time.resumed(at: start + .seconds(10))
        #expect(time.held(at: start + .seconds(60)) == .seconds(10))
    }

    @Test func countsNothingWhileRunning() {
        var time = PausedTime()
        #expect(time.held(at: start + .seconds(5)) == .zero)
        time.resumed(at: start + .seconds(6))
        #expect(time.held(at: start + .seconds(7)) == .zero, "a resume without a pause")
    }

    @Test func addsUpPauses() {
        var time = PausedTime()
        time.paused(at: start)
        time.paused(at: start + .seconds(1))
        time.resumed(at: start + .seconds(2))
        time.paused(at: start + .seconds(10))
        time.resumed(at: start + .seconds(15))
        #expect(time.held(at: start + .seconds(20)) == .seconds(7))
    }

    @Test func countsTheSuspendingClock() {
        var time = PausedTime()
        time.paused(at: start)
        time.resumed(at: start + .milliseconds(100))
        #expect(time.held(at: SuspendingClock.now + .seconds(1)) == .milliseconds(100))
    }
}
