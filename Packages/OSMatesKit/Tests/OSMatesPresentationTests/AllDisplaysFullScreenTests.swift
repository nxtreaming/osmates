import OSMatesDomain
import OSMatesPresentation
import Testing

// View > Enter Full Screen on All Displays: a display for each screen, one window in or out of full screen at a time,
// the guest's displays following the Mac's screens while it lasts, and the machine's count once it ends (ADR-0226).
@Suite struct AllDisplaysFullScreenTests {
    static func screen(_ id: String, _ x: Double, _ y: Double, _ width: Double, _ height: Double, scale: Int = 1)
        -> MacScreen
    {
        MacScreen(id: id, frame: MacRect(x: x, y: y, width: width, height: height), scale: scale)
    }

    // The fake set of the full-screen guest check, as a Debug worker's TestScreens gives it.
    static let menu = screen("menu", 0, 0, 1512, 982, scale: 2)
    static let right = screen("right", 1512, 0, 2560, 1440)
    static let above = screen("above", 0, 982, 1920, 1080)
    static let left = screen("left", -1080, -500, 1080, 1920)

    static func arrangement(_ screens: [Int: MacScreen]) -> AllDisplaysFullScreen.Action {
        .arrange(MacArrangement(screens: screens))
    }

    // Two screens: the machine's window goes first; display 2 waits for the guest to set it up on its new port, or opens
    // again if the person closed it.
    @Test func entersWithTwoScreens() {
        var state = AllDisplaysFullScreen()
        let actions = state.choose(screens: [Self.menu, Self.right], separateSpaces: true, oneDisplay: nil)
        #expect(actions == [.connect([0, 1]), .reopenWindows([1]), .enterFullScreen(display: 0, screen: Self.menu)])
        #expect(state.phase == .entering && state.isOn)
        #expect(state.windowEntered(0) == [Self.arrangement([0: Self.menu, 1: Self.right])])
        #expect(state.windowShown(1) == [.enterFullScreen(display: 1, screen: Self.right)])
        #expect(state.windowEntered(1) == [Self.arrangement([0: Self.menu, 1: Self.right])])
        #expect(state.phase == .on)
    }

    // Four screens whose windows show already: one transition at a time, in ScreenOrder.
    @Test func entersWithFourScreensOneWindowAtATime() {
        var state = AllDisplaysFullScreen()
        for display in 1...3 {
            #expect(state.windowShown(display).isEmpty, "nothing while off")
        }
        let screens = [Self.menu, Self.right, Self.above, Self.left]
        let all = [0: Self.menu, 1: Self.left, 2: Self.above, 3: Self.right]
        #expect(
            state.choose(screens: screens, separateSpaces: true, oneDisplay: nil) == [
                .connect([0, 1, 2, 3]), .enterFullScreen(display: 0, screen: Self.menu),
            ])
        #expect(state.assignment == all)
        #expect(state.windowEntered(0) == [.enterFullScreen(display: 1, screen: Self.left), Self.arrangement(all)])
        #expect(state.windowEntered(1) == [.enterFullScreen(display: 2, screen: Self.above), Self.arrangement(all)])
        #expect(state.windowEntered(2) == [.enterFullScreen(display: 3, screen: Self.right), Self.arrangement(all)])
        #expect(state.windowEntered(3) == [Self.arrangement(all)])
        #expect(state.phase == .on)
    }

    static func on(_ screens: [MacScreen]) -> AllDisplaysFullScreen {
        var state = AllDisplaysFullScreen()
        for display in 1..<screens.count {
            _ = state.windowShown(display)
        }
        _ = state.choose(screens: screens, separateSpaces: true, oneDisplay: nil)
        for display in 0..<screens.count {
            _ = state.windowEntered(display)
        }
        return state
    }

    @Test func aScreenPluggedInConnectsTheLowestFreePort() {
        var state = Self.on([Self.menu, Self.right])
        let three = [0: Self.menu, 1: Self.right, 2: Self.above]
        #expect(
            state.screensChanged(to: [Self.menu, Self.right, Self.above]) == [
                .connect([0, 1, 2]), .reopenWindows([2]), Self.arrangement(three),
            ])
        #expect(state.windowShown(2) == [.enterFullScreen(display: 2, screen: Self.above)])
        #expect(state.windowEntered(2) == [Self.arrangement(three)])
    }

    // Its window leaves full screen before its port disconnects; the guest moves its windows to the others.
    @Test func aScreenUnpluggedTakesItsDisplayAway() {
        var state = Self.on([Self.menu, Self.right, Self.above])
        #expect(state.assignment == [0: Self.menu, 1: Self.above, 2: Self.right])
        #expect(
            state.screensChanged(to: [Self.menu, Self.right]) == [
                .exitFullScreen(display: 1), Self.arrangement([0: Self.menu, 2: Self.right]),
            ])
        #expect(
            state.windowExited(1) == [.connect([0, 2]), Self.arrangement([0: Self.menu, 2: Self.right])])
        #expect(state.phase == .on && state.assignment.keys.sorted() == [0, 2])
        #expect(state.windowHidden(1).isEmpty)
        #expect(
            state.screensChanged(to: [Self.menu, Self.right, Self.above]) == [
                .connect([0, 1, 2]), .reopenWindows([1]),
                Self.arrangement([0: Self.menu, 1: Self.above, 2: Self.right]),
            ], "plugged in again, it takes the free port")
    }

    @Test func aScreenTheFramesOfWhichChangedIsPushedAgain() {
        var state = Self.on([Self.menu, Self.right])
        var moved = Self.right
        moved.frame.y = -300
        #expect(state.screensChanged(to: [Self.menu, moved]) == [Self.arrangement([0: Self.menu, 1: moved])])
    }

    // Every window leaves and enters again, in the new order.
    @Test func theMenuBarMovingToAnotherScreenEntersAgain() {
        var state = Self.on([Self.menu, Self.right])
        var menu = Self.right
        menu.frame = MacRect(x: 0, y: 0, width: 2560, height: 1440)
        var old = Self.menu
        old.frame = MacRect(x: -1512, y: 0, width: 1512, height: 982)
        #expect(state.screensChanged(to: [menu, old]) == [.stopArranging, .exitFullScreen(display: 0)])
        #expect(state.windowExited(0) == [.exitFullScreen(display: 1)])
        #expect(state.windowExited(1) == [.connect([0, 1]), .enterFullScreen(display: 0, screen: menu)])
        #expect(state.assignment == [0: menu, 1: old])
    }

    // A display window the person closed opens for its screen, and enters in its turn.
    @Test func aWindowThePersonClosedOpensForItsScreen() {
        var state = AllDisplaysFullScreen()
        _ = state.windowShown(1)
        #expect(state.windowHidden(1).isEmpty)
        #expect(
            state.choose(screens: [Self.menu, Self.right], separateSpaces: true, oneDisplay: nil) == [
                .connect([0, 1]), .reopenWindows([1]), .enterFullScreen(display: 0, screen: Self.menu),
            ])
        #expect(state.windowShown(1).isEmpty, "it waits for the machine's window")
        #expect(
            state.windowEntered(0) == [
                .enterFullScreen(display: 1, screen: Self.right), Self.arrangement([0: Self.menu, 1: Self.right]),
            ])
    }

    // A window in full screen on another screen leaves it, then enters on its own; the command's exit meanwhile ends it.
    @Test func aWindowInFullScreenOnAnotherScreenMovesToItsOwn() {
        var state = AllDisplaysFullScreen()
        _ = state.windowShown(1)
        _ = state.choose(screens: [Self.menu, Self.right], separateSpaces: true, oneDisplay: nil)
        #expect(state.windowOnAnotherScreen(0) == [.exitFullScreen(display: 0)])
        #expect(state.windowOnAnotherScreen(1).isEmpty, "only the window on its way")
        #expect(state.windowExited(0) == [.enterFullScreen(display: 0, screen: Self.menu)])
        #expect(
            state.windowEntered(0) == [
                .enterFullScreen(display: 1, screen: Self.right), Self.arrangement([0: Self.menu, 1: Self.right]),
            ])

        var leaving = AllDisplaysFullScreen()
        _ = leaving.choose(screens: [Self.menu, Self.right], separateSpaces: true, oneDisplay: nil)
        _ = leaving.windowOnAnotherScreen(0)
        #expect(leaving.choose(screens: [], separateSpaces: true, oneDisplay: nil) == [.stopArranging])
        #expect(leaving.windowExited(0) == [.restoreConnections])
        #expect(!leaving.isOn)
    }

    @Test func aWindowThatLeavesByItselfLeavesAlone() {
        var state = Self.on([Self.menu, Self.right])
        #expect(state.windowExited(1).isEmpty)
        #expect(state.phase == .on)
        #expect(state.windowEntered(1) == [Self.arrangement([0: Self.menu, 1: Self.right])], "it may come back")
        #expect(state.windowExited(0).isEmpty)
        #expect(state.windowExited(1) == [.restoreConnections], "the last one out ends it")
        #expect(state.phase == .off && state.assignment.isEmpty)
    }

    @Test func exitTakesEveryWindowOutAndThePortsBackToTheCount() {
        var state = Self.on([Self.menu, Self.right, Self.above, Self.left])
        #expect(
            state.choose(screens: [], separateSpaces: true, oneDisplay: nil) == [
                .stopArranging, .exitFullScreen(display: 0),
            ])
        #expect(state.phase == .leaving)
        #expect(state.choose(screens: [], separateSpaces: true, oneDisplay: nil).isEmpty)
        #expect(state.windowExited(0) == [.exitFullScreen(display: 1)])
        #expect(state.windowExited(1) == [.exitFullScreen(display: 2)])
        #expect(state.windowExited(2) == [.exitFullScreen(display: 3)])
        #expect(state.windowExited(3) == [.restoreConnections])
        #expect(!state.isOn)
    }

    // A window still on its way in leaves once it is in; one still waiting for the guest never enters.
    @Test func exitWhileEnteringWaitsForTheWindowOnItsWay() {
        var state = AllDisplaysFullScreen()
        _ = state.choose(screens: [Self.menu, Self.right], separateSpaces: true, oneDisplay: nil)
        #expect(state.choose(screens: [], separateSpaces: true, oneDisplay: nil) == [.stopArranging])
        #expect(state.windowEntered(0) == [.exitFullScreen(display: 0)])
        #expect(state.windowShown(1).isEmpty)
        #expect(state.windowExited(0) == [.restoreConnections])
    }

    @Test func aWindowThatCannotEnterLeavesTheOthers() {
        var state = AllDisplaysFullScreen()
        _ = state.windowShown(1)
        _ = state.choose(screens: [Self.menu, Self.right], separateSpaces: true, oneDisplay: nil)
        #expect(state.windowFailedToEnter(0) == [.enterFullScreen(display: 1, screen: Self.right)])
        #expect(state.windowFailedToEnter(1) == [.restoreConnections])
    }

    @Test func withSeparateSpacesOffItExplains() {
        var state = AllDisplaysFullScreen()
        #expect(
            state.choose(screens: [Self.menu, Self.right], separateSpaces: false, oneDisplay: nil) == [
                .explainSeparateSpaces
            ])
        #expect(state.phase == .off)
    }

    @Test func aMacOfOneScreenOrAMachineOfOneDisplayHasItDimmed() {
        var state = AllDisplaysFullScreen()
        #expect(state.choose(screens: [Self.menu], separateSpaces: true, oneDisplay: nil).isEmpty)
        #expect(AllDisplaysFullScreen.unavailable(oneDisplay: nil, screens: 1) == .oneScreen)
        #expect(state.choose(screens: [Self.menu, Self.right], separateSpaces: true, oneDisplay: .macOS).isEmpty)
        #expect(AllDisplaysFullScreen.unavailable(oneDisplay: .macOS, screens: 2) == .oneDisplay(.macOS))
        #expect(AllDisplaysFullScreen.unavailable(oneDisplay: nil, screens: 2) == nil)
        #expect(!state.isOn)
    }

    @Test func aStopEndsItWithoutAWord() {
        var state = Self.on([Self.menu, Self.right])
        state.machineStopped()
        #expect(!state.isOn && state.windowExited(0).isEmpty)
    }
}
