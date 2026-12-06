import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesPresentation
import OSMatesTesting
import Testing

// A display plugged in or out, or a lid closed with another display attached, never asks the guest for a size outside
// full screen: the window fits its new screen and scales the display down (ADR-0170).
extension DisplayWindowSizingTests {
    @Test func aWindowLargerThanItsNewScreenFitsItWithoutAsking() {
        var sizing = windows(2560, 1440, scale: 1)
        sizing.screensChanging(isFullScreen: false)
        let actions = sizing.screensSettled(content: Size(width: 2560, height: 1440), screen: screen)
        #expect(actions == [.resizeWindow(Size(width: 1512, height: 850))])
        #expect(sizing.contentChanged(to: Size(width: 1512, height: 850), at: start) == nil, "its own change")
        #expect(sizing.shown == shown(2560, 1440, scale: 1), "the guest keeps its size")
    }

    @Test func whatAppKitDoesMeanwhileAsksNothing() {
        var sizing = windows(2560, 1440, scale: 1)
        sizing.screensChanging(isFullScreen: false)
        #expect(sizing.contentChanged(to: Size(width: 2560, height: 920), at: start) == nil)
        #expect(sizing.settle(at: start + .seconds(1)) == [])
        let actions = sizing.screensSettled(content: Size(width: 2560, height: 920), screen: screen)
        #expect(actions == [.resizeWindow(Size(width: 1512, height: 850))], "back to the display's shape")
    }

    @Test func aPendingSettleGoesWithTheChange() throws {
        var sizing = windows()
        let changed = sizing.contentChanged(to: Size(width: 1300, height: 850), at: start)
        let deadline = try #require(changed)
        sizing.screensChanging(isFullScreen: false)
        #expect(sizing.settle(at: deadline) == [])
    }

    @Test func aWindowThatFitsStaysAsItIs() {
        var sizing = windows()
        sizing.screensChanging(isFullScreen: false)
        #expect(sizing.screensSettled(content: Size(width: 1440, height: 900), screen: largeScreen) == [])
        #expect(sizing.screensSettled(content: Size(width: 1440, height: 900), screen: screen) == [], "settled once")
        let deadline = sizing.contentChanged(to: Size(width: 1300, height: 850), at: start)
        #expect(deadline != nil, "a change after the screens settled asks again")
    }

    @Test func fullScreenFollowsItsNewScreen() throws {
        var sizing = windows()
        sizing.screensChanging(isFullScreen: true)
        let changed = sizing.contentChanged(to: Size(width: 1512, height: 982), at: start)
        let deadline = try #require(changed)
        #expect(sizing.settle(at: deadline) == [request(3024, 1964)])
        #expect(sizing.screensSettled(content: Size(width: 1512, height: 982), screen: screen) == [])
    }

    @Test func aMacDisplayFitsAsAnyOther() {
        var sizing = macOS()
        sizing.screensChanging(isFullScreen: false)
        let actions = sizing.screensSettled(content: Size(width: 1920, height: 1200), screen: screen)
        #expect(actions == [.resizeWindow(Size(width: 1472, height: 920))])
    }

    @Test func anUnopenedWindowIgnoresTheScreens() {
        var sizing = unopened()
        sizing.screensChanging(isFullScreen: false)
        #expect(sizing.screensSettled(content: Size(width: 1440, height: 900), screen: screen) == [])
    }
}

// Several posts for one display plugged in are one change, which settles once none came for the settle time.
@MainActor @Suite(.timeLimit(.minutes(1))) struct ScreenChangeFollowerTests {
    // Each change starts the settle again, and so reads the clock once.
    @Test func aBurstBeginsOnceAndSettlesOnce() async throws {
        let screens = FakeHostScreenChanges()
        let clock = ManualClock()
        let calls = Locked<[String]>([])
        let follower = ScreenChangeFollower(
            changes: screens, settleTime: .milliseconds(100), clock: clock,
            began: { calls.withLock { $0.append("began") } }, settled: { calls.withLock { $0.append("settled") } })
        defer { follower.stop() }

        for change in 1...3 {
            screens.change()
            try await eventually { clock.looks == change && clock.sleepers == 1 }
            clock.advance(by: .milliseconds(20))
        }
        #expect(calls.value == ["began"])
        clock.advance(by: .milliseconds(100))
        try await eventually { calls.value == ["began", "settled"] }

        screens.change()
        try await eventually { clock.looks == 4 && clock.sleepers == 1 }
        #expect(calls.value == ["began", "settled", "began"])
        clock.advance(by: .milliseconds(100))
        try await eventually { calls.value.count == 4 }
        #expect(calls.value == ["began", "settled", "began", "settled"])
    }

    @Test func endsWhenStopped() async throws {
        let screens = FakeHostScreenChanges()
        let calls = Locked(0)
        let follower = ScreenChangeFollower(
            changes: screens, settleTime: .milliseconds(50), began: { calls.withLock { $0 += 1 } }, settled: {})
        follower.stop()
        screens.change()
        try await Task.sleep(for: .milliseconds(200))
        #expect(calls.value == 0)
    }
}
