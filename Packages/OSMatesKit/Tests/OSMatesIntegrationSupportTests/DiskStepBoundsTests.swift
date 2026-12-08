import OSMatesIntegrationSupport
import Testing

// A disk step's windows on the guest's counter and the bounds they hold its writes to (ADR-0053 point 10).
struct DiskStepBoundsTests {
    @Test func aHoldHasOneWindowThroughTheLoadsNextPass() {
        let windows = DiskStepBounds.held.windows(mark: 100, pass: 130, emptied: 200)
        #expect(windows.map(\.name) == ["the step"])
        #expect(windows.first?.span == 100...130)
        #expect(windows.first?.bound == 1000 && windows.first?.target == nil)
    }

    // The trash's removal runs for minutes while the image's own syncs lag, which the second window allows.
    @Test func aDeleteHasTheStepsSecondThenTheTrashsTen() throws {
        let windows = DiskStepBounds.held.deleting.windows(mark: 100, pass: 130, emptied: 400)
        #expect(windows.map(\.name) == ["the step", "the trash"])
        #expect(windows.map(\.bound) == [1000, 10_000])
        let trash = try #require(windows.last)
        #expect(!trash.span.contains(130) && trash.span.contains(130.001) && trash.span.contains(400))

        let writes = [
            GuestWrite(took: 30, at: 99), GuestWrite(took: 640, at: 120), GuestWrite(took: 1732, at: 250),
            GuestWrite(took: 210, at: 399), GuestWrite(took: 4000, at: 401),
        ]
        #expect(windows.map { $0.longest(of: writes)?.took } == [640, 1732])
        #expect(windows.allSatisfy { ($0.longest(of: writes)?.took ?? 0) < $0.bound })
        let early = writes + [GuestWrite(took: 1100, at: 129)]
        #expect(windows[0].longest(of: early)?.took == 1100, "a delete's return and the pass after it stay at 1 s")
    }

    @Test func aTrashEmptyByThePassLiesInTheStepsWindow() {
        let windows = DiskStepBounds.held.deleting.windows(mark: 100, pass: 130, emptied: 125)
        #expect(windows.map(\.name) == ["the step"])
        #expect(windows.first?.bound == 1000)
    }

    @Test func aDesktopRunBootsAndDeletesItsCopy() {
        let windows = DiskStepBounds.booting.deleting.windows(mark: 0, pass: 90, emptied: 150)
        #expect(windows.map(\.bound) == [10_000, 10_000])
        #expect(windows.map(\.target) == [2000, nil])
        #expect(windows.map(\.limits) == ["bound 10000 ms, target 2000 ms", "bound 10000 ms"])
    }
}
