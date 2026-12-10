import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Testing

// View > Show Apps Only (ADR-0249 points 2, 3 and 14): what refuses it, how it comes on with the display sized to the
// screen, what the desktop window covers, and how it ends.
@Suite struct AppsOnlyStateTests {
    typealias Frame = GuestWindowList.Frame
    typealias Window = GuestWindowList.Window

    // A 1472 x 912 point visible frame at scale 2: the fake's 2944 x 1920 display with its taskbar of 96 pixels below.
    static let visible = MacRect(x: 0, y: 0, width: 1472, height: 912)
    static let start = ContinuousClock.now

    static func at(_ milliseconds: Int) -> ContinuousClock.Instant {
        start + .milliseconds(milliseconds)
    }

    static func conditions(
        offered: Bool = true, agentAnswers: Bool = true, visible: MacRect = Self.visible, isFullScreen: Bool = false,
        style: ShortcutProfile? = nil
    ) -> AppsOnlyState.Conditions {
        AppsOnlyState.Conditions(
            offered: offered, agentAnswers: agentAnswers, visibleFrame: visible, scale: 2, isFullScreen: isFullScreen,
            style: style)
    }

    static func window(
        _ handle: UInt64, z: Int, process: UInt32 = 4120,
        frame: Frame = Frame(left: 200, top: 100, right: 1400, bottom: 900), kind: GuestWindowList.Kind = .main,
        ownedBy: UInt64 = 0, state: GuestWindowList.State = .normal, app: String = "Notepad"
    ) -> Window {
        FakeGuestDesktop.window(
            handle, z: z, process: process, frame: frame, kind: kind, ownedBy: ownedBy, state: state, app: app)
    }

    // On, with the fake's display shown and its first list taken.
    static func on(
        _ windows: [Window], foreground: UInt64? = nil, style: ShortcutProfile? = nil, opening: String? = nil
    ) -> (state: AppsOnlyState, effects: [AppsOnlyState.Effect]) {
        var state = AppsOnlyState()
        _ = state.start(conditions(style: style), opening: opening, at: at(0))
        _ = state.displayShown(width: 2944, height: 1920, at: at(0))
        let effects = state.listed(FakeGuestDesktop.list(windows, foreground: foreground), at: at(10))
        return (state, effects)
    }

    static func specs(_ effects: [AppsOnlyState.Effect], of host: AppsOnlyState.Host = .worker) -> [AppWindowSpec]? {
        effects.compactMap { effect -> [AppWindowSpec]? in
            guard case .windows(host, let specs) = effect else { return nil }
            return specs
        }.last
    }

    // MARK: - Refusals

    @Test func refusesWhatCannotShowItsApps() {
        let refusals: [(AppsOnlyState.Conditions, AppsOnlyState.Refusal)] = [
            (Self.conditions(offered: false), .notOffered),
            (Self.conditions(agentAnswers: false), .noAgent),
            (
                Self.conditions(visible: MacRect(x: 0, y: 0, width: 1000, height: 900)),
                .screenTooSmall(width: 1000, height: 900)
            ),
            (
                Self.conditions(visible: MacRect(x: 0, y: 0, width: 1440, height: 700)),
                .screenTooSmall(width: 1440, height: 700)
            ),
        ]
        for (conditions, refusal) in refusals {
            var state = AppsOnlyState()
            #expect(state.start(conditions, at: Self.at(0)) == [.settled])
            #expect(state.phase == .off && state.reason == refusal.description)
            #expect(state.state(machine: "Windows").reason == refusal.description)
        }
        #expect(AppsOnlyState.refusal(Self.conditions(visible: MacRect(x: 0, y: 0, width: 1024, height: 720))) == nil)
    }

    // MARK: - Coming on

    @Test func sizesTheDisplayToTheVisibleFrameAndWatches() {
        var state = AppsOnlyState()
        #expect(
            state.start(Self.conditions(), at: Self.at(0)) == [
                .holdDisplay, .resizeDisplay(width: 2944, height: 1824, scale: 2), .startWatching,
            ])
        #expect(state.phase == .starting && !state.isOn)
        #expect(state.state(machine: "Windows") == SeamlessState(machine: "Windows", on: false, windows: 0, apps: 0))
    }

    @Test func leavesFullScreenFirst() {
        var state = AppsOnlyState()
        #expect(state.start(Self.conditions(isFullScreen: true), at: Self.at(0)) == [.leaveFullScreen])
        #expect(state.listed(FakeGuestDesktop.list([]), at: Self.at(5)).isEmpty, "no watch yet")
        #expect(
            state.fullScreenLeft(at: Self.at(500)) == [
                .holdDisplay, .resizeDisplay(width: 2944, height: 1824, scale: 2), .startWatching,
            ])
        #expect(state.fullScreenLeft(at: Self.at(600)).isEmpty)
    }

    // The first list hides the machine window, takes the taskbar outside the visible frame, and shows the windows with
    // the foreground's in front.
    @Test func comesOnAtTheFirstList() {
        let (state, effects) = Self.on([Self.window(1, z: 0)])
        let spec = AppWindowSpec(
            id: 1, title: "Untitled - Notepad", frame: MacRect(x: 96.5, y: 458.5, width: 607, height: 403.5),
            content: MacRect(x: 3.5, y: 3.5, width: 600, height: 400),
            crop: DisplayRect(x: 200, y: 100, width: 1200, height: 800), cornerRadius: 8, canBecomeKey: true,
            ignoresInput: false, minimized: false, ownedBy: 0, order: 0, front: true, listed: true)
        #expect(
            effects == [
                .hideMachineWindow, .settled, .resizeDisplay(width: 2944, height: 1920, scale: 2),
                .windows(.worker, [spec]), .frames(true),
            ])
        #expect(state.isOn)
        #expect(state.state(machine: "Windows") == SeamlessState(machine: "Windows", on: true, windows: 1, apps: 1))
    }

    @Test func asksAgainOnlyWhenTheSizeChanges() {
        var (state, _) = Self.on([Self.window(1, z: 0)])
        let again = state.listed(FakeGuestDesktop.list([Self.window(1, z: 0)], generation: 2), at: Self.at(20))
        #expect(!again.contains { if case .resizeDisplay = $0 { true } else { false } })
        let wider = MacRect(x: 0, y: 0, width: 1512, height: 945)
        let size = SeamlessLayout.displaySize(
            visibleWidth: 1512, visibleHeight: 945, scale: 2,
            outside: PixelInsets(left: 0, top: 0, right: 0, bottom: 96))
        let changed = state.screenChanged(visibleFrame: wider, scale: 2, at: Self.at(30))
        #expect(changed.first == .resizeDisplay(width: size.width, height: size.height, scale: 2))
    }

    // The app a launcher's person opened: the guest opens it, or its windows come forward.
    @Test func opensTheAppItWasAskedFor() {
        let opened = Self.on([Self.window(1, z: 0)], opening: "Paint").effects
        #expect(opened.contains(.openApp("Paint")))
        var (state, _) = Self.on([Self.window(1, z: 1), Self.window(2, z: 0, app: "Paint")], foreground: 2)
        let effects = state.start(Self.conditions(), opening: "Notepad", at: Self.at(20))
        #expect(!effects.contains(.openApp("Notepad")))
        #expect(Self.specs(effects)?.first { $0.id == 1 }?.front == true)
        #expect(effects.last == .settled)
    }

    // MARK: - The desktop window (ADR-0249 point 14)

    @Test func showsTheDesktopWhileItIsNotThePersons() {
        var (state, _) = Self.on([Self.window(1, z: 0)])
        let desktop = MacRect(x: 0, y: -48, width: 1472, height: 960)
        #expect(state.watchFailed(.locked, at: Self.at(20)) == [.showDesktop(desktop)])
        #expect(state.cover == .locked)
        #expect(state.watchFailed(.prompt, at: Self.at(30)).isEmpty, "the desktop shows already")
        #expect(state.cover == .prompt)
        let back = state.listed(FakeGuestDesktop.list([Self.window(1, z: 0)], generation: 2), at: Self.at(40))
        #expect(back.first == .hideDesktop)
        #expect(state.cover == nil)
        #expect(state.watchFailed(.notSignedIn, at: Self.at(50)) == [.showDesktop(desktop)])
        #expect(state.cover == .signIn)
    }

    // A watch answers within its wait; 5 s past it, the guest is silent.
    @Test func showsTheDesktopWhenTheAgentIsSilent() {
        var (state, _) = Self.on([Self.window(1, z: 0)])
        state.watchStarted(waiting: .seconds(10), at: Self.at(100))
        #expect(state.nextDeadline == Self.at(15_100))
        #expect(state.tick(at: Self.at(15_000)).isEmpty)
        #expect(state.tick(at: Self.at(15_100)) == [.showDesktop(MacRect(x: 0, y: -48, width: 1472, height: 960))])
        #expect(state.cover == .silent)
    }

    // An agent that went away, or whose connection closed, is the guest gone silent: the desktop shows, the watch
    // tries again, and its next list ends the cover. Nothing but the machine or the person ends the view.
    @Test func anAgentThatDoesNotAnswerShowsTheDesktop() {
        var (state, _) = Self.on([Self.window(1, z: 0)])
        #expect(
            state.watchFailed(.unanswered, at: Self.at(20)) == [
                .showDesktop(MacRect(x: 0, y: -48, width: 1472, height: 960))
            ])
        #expect(state.isOn && state.cover == .silent)
        #expect(state.watchFailed(.unanswered, at: Self.at(1_020)).isEmpty)
        #expect(state.isOn)
        let back = state.listed(FakeGuestDesktop.list([Self.window(1, z: 0)], generation: 2), at: Self.at(2_000))
        #expect(back.first == .hideDesktop)
        #expect(state.cover == nil)
    }

    @Test func eachFailureOfTheWatchIsWhatTheViewDoes() {
        typealias Failure = AppsOnlyState.WatchFailure
        #expect(Failure(ServiceError.guestAgentUnavailable("The guest closed the connection.")) == .unanswered)
        #expect(Failure(ServiceError.guestAgentUnavailable("The agent sent a reply with no result.")) == .unanswered)
        #expect(Failure(ServiceError.guestAgentBusy("busy")) == .unanswered)
        #expect(Failure(ServiceError.guestScreenLocked(machine: nil, user: "person")) == .locked)
        #expect(Failure(ServiceError.guestPromptShows(machine: nil, user: "person")) == .prompt)
        #expect(Failure(ServiceError.guestNotSignedIn(machine: nil, atScreen: nil)) == .notSignedIn)
        guard case .failed = Failure(ServiceError.guestFeatureUnavailable("No windows/watch here.")) else {
            Issue.record("an agent without the method ends the view")
            return
        }
    }

    @Test func aLockedScreenAtTheStartComesOnWithTheDesktop() {
        var state = AppsOnlyState()
        _ = state.start(Self.conditions(), at: Self.at(0))
        #expect(
            state.watchFailed(.locked, at: Self.at(10)) == [
                .hideMachineWindow, .settled, .showDesktop(MacRect(x: 0, y: 0, width: 1472, height: 912)),
            ])
        #expect(state.isOn)
    }

    // MARK: - Ending

    @Test func nobodySignedInRefusesTheStart() {
        var state = AppsOnlyState()
        _ = state.start(Self.conditions(), at: Self.at(0))
        #expect(state.watchFailed(.notSignedIn, at: Self.at(10)) == [.stopWatching, .releaseDisplay, .settled])
        #expect(state.phase == .off)
        #expect(state.reason == AppsOnlyState.Refusal.notSignedIn.description)
    }

    // A launcher that started its machine finds the sign-in screen: the desktop shows whole there, and the app opens
    // once someone signed in.
    @Test func aLauncherWaitsForASignInOnTheWholeDesktop() {
        var state = AppsOnlyState()
        _ = state.start(Self.conditions(), opening: "Notepad", at: Self.at(0))
        #expect(
            state.watchFailed(.notSignedIn, at: Self.at(10)) == [
                .hideMachineWindow, .settled, .showDesktop(MacRect(x: 0, y: 0, width: 1472, height: 912)),
            ])
        #expect(state.isOn && state.cover == .signIn)
        _ = state.displayShown(width: 2944, height: 1920, at: Self.at(20))
        let effects = state.listed(FakeGuestDesktop.list([]), at: Self.at(30))
        #expect(state.cover == nil)
        #expect(effects.contains(.hideDesktop) && effects.contains(.openApp("Notepad")), "\(effects)")
    }

    @Test func aFailedWatchEndsItWithItsReason() {
        var (state, _) = Self.on([Self.window(1, z: 0)])
        #expect(
            state.watchFailed(.failed("The agent went away."), at: Self.at(20)) == [
                .endHost(.worker, reason: "The agent went away."), .frames(false), .stopWatching, .releaseDisplay,
                .showMachineWindow, .settled,
            ])
        #expect(state.state(machine: "Windows").reason == "The agent went away.")
    }

    @Test func leavingClosesTheWindowsAndShowsTheMachineWindow() {
        var (state, _) = Self.on([Self.window(1, z: 0)])
        _ = state.watchFailed(.locked, at: Self.at(20))
        #expect(
            state.leave() == [
                .endHost(.worker, reason: nil), .hideDesktop, .frames(false), .stopWatching, .releaseDisplay,
                .showMachineWindow, .settled,
            ])
        #expect(state.phase == .off && state.reason == nil)
        #expect(state.leave().isEmpty)
    }

    // A pause shows the machine window's page; a stop leaves the window hidden, which ends the worker.
    @Test func theMachineEndingEndsIt() {
        var paused = Self.on([Self.window(1, z: 0)]).state
        #expect(paused.machineEnded("Windows is paused.", showsMachineWindow: true).contains(.showMachineWindow))
        var stopped = Self.on([Self.window(1, z: 0)]).state
        let effects = stopped.machineEnded("Windows stopped.", showsMachineWindow: false)
        #expect(!effects.contains(.showMachineWindow))
        #expect(effects.first == .endHost(.worker, reason: "Windows stopped."))
    }

    // A key and a button the person holds in the guest go up as it ends.
    @Test func lettingGoOfInputAtTheEnd() {
        var (state, _) = Self.on([Self.window(1, z: 0)])
        _ = state.key(
            .worker, .keyDown(.a, isRepeat: false, characters: "a"), serial: 1, window: 1,
            macModifiers: [], at: Self.at(20))
        let press = AppsOnlyState.PointerEvent(
            kind: .down, button: 0, location: MacPoint(x: 150, y: 700), window: 1)
        _ = state.pointer(.worker, press, at: Self.at(30))
        let effects = state.leave()
        #expect(effects.contains(.keys([.up(.a)])))
        #expect(effects.contains(.pointer(.release(.left, DisplayPoint(x: 300, y: 424)))))
    }
}
