import Testing

@testable import OSMatesVirtualization

// The time a Virtualization.framework machine stood paused, which its agent's deadlines leave out (ADR-0053).
@Suite struct PausedTimeTests {
    let start = ContinuousClock.now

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
}
