import OSMatesDomain
import OSMatesPresentation
import Testing

// The person's pointer while an agent drives the machine and while they do (ADR-0085).
@Suite struct SharedControlTests {
    func watching() -> SharedControl {
        var control = SharedControl()
        _ = control.watchingBegan()
        return control
    }

    func press(_ button: MouseButton? = .left, overDisplay: Bool = true, key: Bool = true) -> SharedControl.Event {
        .press(button, overDisplay: overDisplay, windowIsKey: key)
    }

    func scroll(
        _ phase: SharedControl.Phase = .none, momentum: SharedControl.Phase = .none, moves: Bool = true,
        at time: Double = 0, overDisplay: Bool = true
    ) -> SharedControl.Event {
        .scroll(overDisplay: overDisplay, phase: phase, momentum: momentum, moves: moves, at: time)
    }

    @Test func dropsMovesWhileAnAgentDrives() {
        var control = watching()

        #expect(control.route(.move(overDisplay: true)) == .drop)
        #expect(control.route(.move(overDisplay: false)) == .pass(counts: false))
    }

    // InputCapture routes a trackpad's touches (NSEvent's `.gesture` type), pressure and tablet events as `.other`.
    @Test func dropsTouchesPressureAndTabletEventsAndNeverTakesControlForThem() {
        var control = watching()

        #expect(control.route(.other(overDisplay: true)) == .drop)
        #expect(control.route(.other(overDisplay: false)) == .pass(counts: false))
    }

    @Test func aTrackpadsTouchesNeverCountWhileThePersonDrives() {
        var control = SharedControl()

        #expect(control.route(.other(overDisplay: true)) == .pass(counts: false))
        #expect(control.route(.other(overDisplay: false)) == .pass(counts: false))
    }

    @Test func aPressOverTheKeyWindowsDisplayTakesControlAndGoesNowhere() {
        var control = watching()

        #expect(control.route(press()) == .takeControl(activates: false))
        #expect(control.route(.drag(.left)) == .drop)
        control.watchingEnded()
        #expect(control.route(.drag(.left)) == .drop, "the takeover's drags go nowhere once the person drives")
        #expect(control.route(.release(.left)) == .drop)
        #expect(control.route(press()) == .pass(counts: true))
    }

    @Test func aPressInAWindowThatIsNotKeyActivatesAndTakesControl() {
        var control = watching()

        #expect(control.route(press(key: false)) == .takeControl(activates: true))
        #expect(control.route(.drag(.left)) == .drop)
        #expect(control.route(.release(.left)) == .drop)
    }

    @Test func pressesOnTheBarsAndTheTitleBarPass() {
        var control = watching()

        #expect(control.route(press(overDisplay: false)) == .pass(counts: false))
        #expect(control.route(press(overDisplay: false, key: false)) == .pass(counts: false))
    }

    @Test func aScrollGestureTakesControlOnceAndIsDroppedToItsEnd() {
        var control = watching()

        #expect(control.route(scroll(.began, moves: false, at: 0)) == .drop)
        #expect(control.route(scroll(.changed, at: 0.01)) == .takeControl(activates: false))
        #expect(control.route(scroll(.changed, at: 0.02)) == .drop)
        control.watchingEnded()
        #expect(control.route(scroll(.ended, at: 0.03)) == .drop)
        #expect(control.route(scroll(momentum: .began, at: 0.04)) == .drop)
        #expect(control.route(scroll(momentum: .changed, at: 0.05)) == .drop)
        #expect(control.route(scroll(momentum: .ended, at: 0.06)) == .drop)
        #expect(control.route(scroll(.began, at: 1)) == .pass(counts: true), "the next gesture is the person's")
    }

    @Test func aWheelWithoutPhasesTakesControlOnce() {
        var control = watching()

        #expect(control.route(scroll(at: 0)) == .takeControl(activates: false))
        #expect(control.route(scroll(at: 0.2)) == .drop)
        control.watchingEnded()
        #expect(control.route(scroll(at: 0.4)) == .drop, "still within 0.3 s of the one before")
        #expect(control.route(scroll(at: 0.8)) == .pass(counts: true))
        #expect(control.route(scroll(at: 0.9)) == .pass(counts: false), "one count a gesture")
    }

    @Test(arguments: [SharedControl.Phase.began, .none]) func aTrackpadGestureTakesControl(phase: SharedControl.Phase) {
        var control = watching()

        #expect(control.route(.gesture(overDisplay: true, phase: phase, at: 0)) == .takeControl(activates: false))
        #expect(control.route(.gesture(overDisplay: true, phase: .changed, at: 0.1)) == .drop)
        #expect(control.route(.gesture(overDisplay: false, phase: .began, at: 1)) == .pass(counts: false))
    }

    @Test func aReleaseOfAPressTheGuestGotPasses() {
        var control = SharedControl()
        #expect(control.route(press(.right)) == .pass(counts: true))

        #expect(control.watchingBegan() == [.right])
        #expect(control.route(.drag(.right)) == .drop)
        #expect(control.route(.release(.right)) == .pass(counts: false))
        #expect(control.route(.release(.right)) == .drop)
    }

    @Test func aRedeliveredEventIsDroppedUnlessItIsARelease() {
        var control = SharedControl()
        _ = control.route(press())
        _ = control.watchingBegan()

        #expect(control.route(.drag(.left), redelivered: true) == .drop)
        #expect(control.route(.move(overDisplay: false), redelivered: true) == .drop)
        #expect(control.route(.release(.left), redelivered: true) == .pass(counts: false))
    }

    @Test func countsThePersonsInputWithoutAnAgent() {
        var control = SharedControl()

        #expect(control.route(press()) == .pass(counts: true))
        #expect(control.route(.release(.left)) == .pass(counts: false))
        #expect(control.route(scroll(.began, at: 0)) == .pass(counts: true))
        #expect(control.route(.gesture(overDisplay: true, phase: .began, at: 1)) == .pass(counts: true))
        #expect(control.route(.move(overDisplay: true)) == .pass(counts: false))
        #expect(control.route(press(overDisplay: false)) == .pass(counts: false))
    }

    // The click that makes the window key only does that, as before an agent drove (ADR-0048).
    @Test func theActivatingClickReachesNothingWhileThePersonDrives() {
        var control = SharedControl()

        #expect(control.route(press(key: false)) == .activate)
        #expect(control.route(.drag(.left)) == .drop)
        #expect(control.route(.release(.left)) == .drop)
    }

    @Test func everythingPassesWhilePaused() {
        var control = watching()
        control.watchingEnded()

        #expect(control.route(.move(overDisplay: true)) == .pass(counts: false))
        #expect(control.route(press()) == .pass(counts: true))
        #expect(control.route(.drag(.left)) == .pass(counts: false))
        #expect(control.route(.release(.left)) == .pass(counts: false))
        #expect(control.route(.other(overDisplay: true)) == .pass(counts: false))
    }
}
