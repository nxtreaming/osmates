import AppKit
import OSMatesApplication
import OSMatesDomain
import OSMatesInterface
import OSMatesPlatform
import OSMatesPresentation

// View > Enter Full Screen on All Displays: AllDisplaysFullScreen's actions on the machine's windows, the machine
// window as display 0 and a window for each display after it, and on the runner's ports and the guest's layout
// (ADR-0226).
@MainActor
final class AllDisplaysController {
    struct Window {
        let window: NSWindow
        let sizer: DisplayWindowSizer
        // A move of the mode's own, which the window does not keep as the person's.
        let place: (NSRect) -> Void
    }

    private(set) var state = AllDisplaysFullScreen()
    private let screens: any HostScreens
    private let model: MachineWindowModel
    // Why the machine shows one display, nil when it shows up to 4.
    private let oneDisplay: OneDisplayReason?
    private let log: (String) -> Void
    // A Debug worker's TestScreens: the windows stay on the real screens and ask for the fake ones' sizes.
    var feignsScreens: () -> Bool = { false }
    var window: (Int) -> Window? = { _ in nil }
    var explainSeparateSpaces: () -> Void = {}
    // Opens the windows of these displays that the person closed.
    var reopenWindows: (Set<Int>) -> Void = { _ in }
    private var follower: ScreenChangeFollower?
    private var arranging: Task<Void, Never>?
    private var transitionWait: Task<Void, Never>?
    // Each window's frame before the mode moved it, which it gets back at the end unless the person moved it since.
    private var frames: [Int: (before: NSRect, placed: NSRect)] = [:]

    // AppKit answers a full-screen change within this, or it did not take it.
    static let transitionTime = Duration.seconds(5)
    // The longest the guest takes the windows' sizes before the arrangement goes anyway.
    static let sizeWait = Duration.seconds(20)

    init(
        screens: any HostScreens, model: MachineWindowModel, oneDisplay: OneDisplayReason?,
        log: @escaping (String) -> Void
    ) {
        self.screens = screens
        self.model = model
        self.oneDisplay = oneDisplay
        self.log = log
        follower = ScreenChangeFollower(
            changes: screens, began: {}, settled: { [weak self] in self?.screensSettled() })
    }

    // The menu item's and the toolbar item's title, state and help.
    var title: String {
        state.isOn ? MachineWindowWords.exitFullScreenOnAllDisplays : MachineWindowWords.enterFullScreenOnAllDisplays
    }

    var help: String {
        guard !state.isOn else { return MachineWindowWords.exitFullScreenOnAllDisplaysHelp }
        switch AllDisplaysFullScreen.unavailable(oneDisplay: oneDisplay, screens: screens.screens.count) {
        case .oneDisplay(let reason)?: return reason.description
        case .oneScreen?: return MachineWindowWords.allDisplaysNeedsScreens
        case nil: return MachineWindowWords.enterFullScreenOnAllDisplaysHelp
        }
    }

    var isEnabled: Bool {
        state.isOn || AllDisplaysFullScreen.unavailable(oneDisplay: oneDisplay, screens: screens.screens.count) == nil
    }

    func choose() {
        perform(
            state.choose(
                screens: screens.screens, separateSpaces: screens.haveSeparateSpaces, oneDisplay: oneDisplay))
    }

    func windowShown(_ display: Int) {
        perform(state.windowShown(display))
    }

    func windowHidden(_ display: Int) {
        perform(state.windowHidden(display))
    }

    func windowEntered(_ display: Int) {
        endTransitionWait()
        perform(state.windowEntered(display))
    }

    // AppKit finishes a window's exit after its notice, so a window that enters again on its own screen does so on the
    // next turn of the main loop.
    func windowExited(_ display: Int) {
        endTransitionWait()
        Task { [weak self] in
            guard let self else { return }
            perform(state.windowExited(display))
        }
    }

    func windowFailedToEnter(_ display: Int) {
        endTransitionWait()
        log("Display \(display + 1)'s window did not enter full screen")
        perform(state.windowFailedToEnter(display))
    }

    private func windowOnAnotherScreen(_ display: Int) {
        perform(state.windowOnAnotherScreen(display))
    }

    // The machine stopped; its windows leave full screen with it.
    func machineStopped() {
        state.machineStopped()
        arranging?.cancel()
        endTransitionWait()
        frames = [:]
    }

    func stop() {
        machineStopped()
        follower?.stop()
        follower = nil
    }

    private func screensSettled() {
        guard state.isOn else { return }
        perform(state.screensChanged(to: screens.screens))
    }

    private func perform(_ actions: [AllDisplaysFullScreen.Action]) {
        for action in actions {
            switch action {
            case .explainSeparateSpaces: explainSeparateSpaces()
            case .connect(let ports): connect(ports)
            case .reopenWindows(let displays): reopenWindows(displays)
            case .restoreConnections: end()
            case .enterFullScreen(let display, let screen): enter(display, on: screen)
            case .exitFullScreen(let display): exit(display)
            case .arrange(let arrangement): arrange(arrangement)
            case .stopArranging: stopArranging()
            }
        }
    }

    private func connect(_ ports: Set<Int>?) {
        let model = model
        let log = log
        Task {
            do {
                try await model.connectFullScreenDisplays(ports)
            } catch {
                log("The displays' ports did not change for full screen on all displays: \(error)")
            }
        }
    }

    // The window goes inside its screen's visible frame, where AppKit takes it to full screen (`apple.md` 1.5).
    private func enter(_ display: Int, on screen: MacScreen) {
        guard let entry = window(display) else {
            Task { [weak self] in self?.windowFailedToEnter(display) }
            return
        }
        let window = entry.window
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        if !window.isVisible {
            window.orderFront(nil)
        }
        if feignsScreens() {
            entry.sizer.feignedFullScreen = (
                DisplayWindowSizing.Size(width: screen.fullScreenArea.width, height: screen.fullScreenArea.height),
                screen.scale
            )
        } else if let target = NSScreen.screens.first(where: { SystemHostScreens.uuid(of: $0) == screen.id }),
            window.screen != target
        {
            guard !window.styleMask.contains(.fullScreen) else {
                Task { [weak self] in self?.windowOnAnotherScreen(display) }
                return
            }
            let visible = target.visibleFrame
            var frame = window.frame
            frame.size = NSSize(width: min(frame.width, visible.width), height: min(frame.height, visible.height))
            frame.origin = NSPoint(x: visible.midX - frame.width / 2, y: visible.midY - frame.height / 2)
            frames[display] = (window.frame, frame)
            entry.place(frame)
        }
        guard !window.styleMask.contains(.fullScreen) else {
            Task { [weak self] in self?.windowEntered(display) }
            return
        }
        waitForTransition(of: display, entering: true)
        window.toggleFullScreen(nil)
    }

    private func exit(_ display: Int) {
        guard let window = window(display)?.window, window.styleMask.contains(.fullScreen) else {
            Task { [weak self] in self?.windowExited(display) }
            return
        }
        waitForTransition(of: display, entering: false)
        window.toggleFullScreen(nil)
    }

    private func stopArranging() {
        arranging?.cancel()
        let model = model
        Task { await model.arrangeDisplays(nil) }
    }

    // The ports go back to the machine's count; each window gets back the frame the mode moved it from.
    private func end() {
        arranging?.cancel()
        connect(nil)
        for display in DisplaySpec.indices {
            guard let entry = window(display) else { continue }
            entry.sizer.feignedFullScreen = nil
            if let frames = frames[display], entry.window.frame == frames.placed,
                !entry.window.styleMask.contains(.fullScreen)
            {
                entry.place(frames.before)
            }
        }
        frames = [:]
    }

    // Once the windows of the mode asked for their sizes there and the guest took them.
    private func arrange(_ arrangement: MacArrangement) {
        arranging?.cancel()
        let displays = Array(arrangement.screens.keys)
        arranging = Task { [weak self] in
            try? await Task.sleep(for: DisplayWindowSizing.settleTime + .milliseconds(50))
            let deadline = ContinuousClock.now + Self.sizeWait
            while !Task.isCancelled, ContinuousClock.now < deadline,
                let self, !displays.allSatisfy({ self.window($0)?.sizer.isQuiet ?? true })
            {
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard !Task.isCancelled, let self, state.isOn else { return }
            await model.arrangeDisplays(arrangement)
        }
    }

    // A window AppKit never answers for counts as one that did not take the change.
    private func waitForTransition(of display: Int, entering: Bool) {
        transitionWait?.cancel()
        transitionWait = Task { [weak self] in
            try? await Task.sleep(for: Self.transitionTime)
            guard !Task.isCancelled, let self else { return }
            log("Display \(display + 1)'s window did not \(entering ? "enter" : "leave") full screen in time")
            if entering {
                windowFailedToEnter(display)
            } else {
                windowExited(display)
            }
        }
    }

    private func endTransitionWait() {
        transitionWait?.cancel()
        transitionWait = nil
    }
}
