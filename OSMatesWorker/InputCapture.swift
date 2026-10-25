import AppKit
import OSMatesDomain
import OSMatesPlatform
import OSMatesPresentation

// A local monitor, so that captured keys reach the display view's input past the menus (ADR-0048), and only through
// the router, which lets go of everything the guest holds of the person's when capture ends (ADR-0054).
@MainActor
final class InputCapture {
    private weak var window: MachineWindow?
    private let container: DisplayContainerView
    private let input: any DisplayInput
    private var router: KeyRouter<NSEvent>
    private(set) var state: CaptureState
    private var monitor: Any?
    private var voiceOver: NSKeyValueObservation?
    // A mouse-down that made the window key, whose release and drags go nowhere either.
    private var swallowsClick = false
    // While captured: a modifier's release that went to another event loop shows in the Mac's state only.
    private var watch: Timer?
    private var goneBefore: Set<Key> = []
    // A menu's tracking and a window drag, whose own event loops take releases.
    private var tracking: [any NSObjectProtocol] = []

    var changed: ((CaptureState.Change) -> Void)?
    // The person's click, scroll or key in the display, which agents' input never is: it pauses an agent that drives
    // the machine (ADR-0077 point 9).
    var personUsed: (() -> Void)?

    static let watchInterval: TimeInterval = 0.25

    // Unattended, the window opened without the person's request and waits for them (ADR-0074).
    init(
        window: MachineWindow, container: DisplayContainerView, input: any DisplayInput, style: ShortcutProfile?,
        system: GuestOperatingSystem?, attended: Bool
    ) {
        self.window = window
        self.container = container
        self.input = input
        state = CaptureState(attended: attended)
        router = KeyRouter(
            style: style, system: system, watchesReleaseChord: !NSWorkspace.shared.isVoiceOverEnabled)
        monitor = NSEvent.addLocalMonitorForEvents(matching: Self.events) { [weak self] event in
            self?.handle(event) ?? event
        }
        voiceOver = NSWorkspace.shared.observe(\.isVoiceOverEnabled) { [weak self] workspace, _ in
            let enabled = workspace.isVoiceOverEnabled
            Task { @MainActor in self?.router.watchesReleaseChord = !enabled }
        }
        let center = NotificationCenter.default
        tracking = [
            center.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) {
                [weak self] _ in
                MainActor.assumeIsolated { self?.trackingBegan() }
            },
            center.addObserver(forName: NSWindow.willMoveNotification, object: window, queue: .main) {
                [weak self] _ in
                MainActor.assumeIsolated { self?.trackingBegan() }
            },
        ]
    }

    func end() {
        monitor.map(NSEvent.removeMonitor)
        monitor = nil
        voiceOver = nil
        tracking.forEach(NotificationCenter.default.removeObserver)
        tracking = []
        apply(state.machineChanged(takesInput: false))
    }

    private static let events: NSEvent.EventTypeMask = [
        .keyDown, .keyUp, .flagsChanged, .leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseDown,
        .rightMouseUp, .rightMouseDragged, .otherMouseDown, .otherMouseUp, .otherMouseDragged, .scrollWheel,
    ]

    // MARK: - What capture follows

    var pasteIsTheMacs: Bool {
        get { router.pasteIsTheMacs }
        set { router.pasteIsTheMacs = newValue }
    }

    // A change applies at the next Command press.
    var style: ShortcutProfile? {
        get { router.style }
        set { router.style = newValue }
    }

    func firstResponderChanged(_ responder: NSResponder?) {
        apply(state.focusChanged(displayHasFocus: responder === container.displayView))
    }

    func windowKeyChanged(_ isKey: Bool) {
        apply(state.keyChanged(windowIsKey: isKey))
    }

    func machineChanged(takesInput: Bool) {
        apply(state.machineChanged(takesInput: takesInput))
    }

    // Machine > Capture Keyboard.
    func capture() {
        guard let window else { return }
        state.personCame()
        window.makeKeyAndOrderFront(nil)
        _ = window.makeFirstResponder(container.displayView)
    }

    // A click on the Dock icon.
    func personCame() {
        state.personCame()
    }

    // osmatesd's showWindow: a window the person had not come to yet gives the display the focus.
    func shownForThePerson() {
        guard state.shownForThePerson(), let window else { return }
        _ = window.makeFirstResponder(container.displayView)
    }

    // Machine > Release Keyboard, and the chord.
    func release() {
        let change = state.personReleases()
        _ = window?.makeFirstResponder(container)
        apply(change)
    }

    private func apply(_ change: CaptureState.Change) {
        container.isCaptured = state.isCaptured
        switch change {
        case .captured:
            startWatching()
        case .released:
            stopWatching()
            input.release(router.captureEnded())
        case .none:
            break
        }
        if change != .none {
            changed?(change)
        }
    }

    // MARK: - Events

    private func handle(_ event: NSEvent) -> NSEvent? {
        guard let window, !input.isRedelivered(event) else { return event }
        switch event.type {
        case .keyDown, .keyUp, .flagsChanged:
            if state.drops(event, for: window) {
                return nil
            }
            // AppKit hands key events to the key window's first responder whatever window they name.
            guard event.window === window || window.isKeyWindow else { return event }
            guard state.isCaptured else {
                // A display that keeps the focus while its machine starts, pauses or stops takes no keys.
                guard window.firstResponder === container.displayView else { return event }
                if event.type == .keyDown {
                    _ = NSApp.mainMenu?.performKeyEquivalent(with: event)
                }
                return nil
            }
            let key = MacKeyEvent(event)
            let outcome = router.route(Self.routed(key), event, macModifiers: key.modifierKeys)
            if event.type == .keyDown, outcome.reachesGuest {
                personUsed?()
            }
            _ = input.deliver(outcome.steps, pointer: nil)
            if outcome.releasesKeyboard {
                release()
            }
            return nil
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            state.follow(event, in: window)
            guard event.window === window, container.showsDisplay(at: event.locationInWindow) else { return event }
            personUsed?()
            guard window.isKeyWindow else {
                swallowsClick = true
                window.makeKeyAndOrderFront(nil)
                return nil
            }
            if state.clickCaptures {
                _ = window.makeFirstResponder(container.displayView)
            }
            return pointer(event, .pointer(ButtonRelease.button(of: event)))
        case .scrollWheel:
            guard event.window === window, container.showsDisplay(at: event.locationInWindow) else { return event }
            personUsed?()
            return pointer(event, .pointer(nil))
        default:
            guard event.window === window else { return event }
            let isButtonUp = [.leftMouseUp, .rightMouseUp, .otherMouseUp].contains(event.type)
            if swallowsClick {
                if isButtonUp {
                    swallowsClick = false
                }
                return nil
            }
            if isButtonUp, let button = ButtonRelease.button(of: event) {
                router.buttonUp(button)
            }
            return input.passes(event)
        }
    }

    private func pointer(_ event: NSEvent, _ routed: KeyRouter<NSEvent>.Event) -> NSEvent? {
        guard state.isCaptured else { return input.passes(event) }
        let outcome = router.route(routed, event, macModifiers: MacKeyEvent(event).modifierKeys)
        return input.deliver(outcome.steps, pointer: event)
    }

    private static func routed(_ key: MacKeyEvent) -> KeyRouter<NSEvent>.Event {
        guard let named = key.key else { return .unnamed }
        switch key.event.type {
        case .keyDown: return .keyDown(named, isRepeat: key.event.isARepeat, characters: key.event.characters)
        case .keyUp: return .keyUp(named)
        default: return named.modifier != nil || named == .capsLock ? .modifier(named, isDown: key.isDown) : .unnamed
        }
    }

    // MARK: - Releases that went elsewhere

    // The keys and buttons the guest holds go up as they do when capture ends.
    private func trackingBegan() {
        input.release(router.trackingBegan())
    }

    // The Dock's app switcher, a menu or a window drag may take a modifier's release while the window stays key; the
    // Mac's modifier state, read twice a quarter second apart so that a release still queued is not taken for one,
    // lets go of it in the guest.
    private func startWatching() {
        watch?.invalidate()
        goneBefore = []
        watch = Timer.scheduledTimer(withTimeInterval: Self.watchInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkModifiers() }
        }
    }

    private func stopWatching() {
        watch?.invalidate()
        watch = nil
        goneBefore = []
    }

    private func checkModifiers() {
        guard router.holdsModifiers else {
            goneBefore = []
            return
        }
        let mac = MacKeyEvent.modifierKeys(of: NSEvent.modifierFlags)
        let gone = router.modifiersGone(from: mac)
        defer { goneBefore = gone }
        guard !gone.isEmpty, gone.isSubset(of: goneBefore) else { return }
        _ = input.deliver(router.sync(to: mac), pointer: nil)
    }
}

// The machine stopped and its window stays: until the person comes to it, keys go nowhere still, so that Return or ⌘R
// typed for another app does not start the machine (ADR-0074).
@MainActor
final class StoppedWindowKeys {
    private weak var window: NSWindow?
    private(set) var state: CaptureState
    private var monitor: Any?

    init(window: NSWindow, state: CaptureState) {
        self.window = window
        self.state = state
        monitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .keyUp, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] event in
            self?.handle(event) ?? event
        }
    }

    isolated deinit {
        monitor.map(NSEvent.removeMonitor)
    }

    // A click on the Dock icon, or osmatesd's showWindow.
    func personCame() {
        state.personCame()
    }

    private func handle(_ event: NSEvent) -> NSEvent? {
        guard let window else { return event }
        switch event.type {
        case .keyDown, .keyUp, .flagsChanged:
            return state.drops(event, for: window) ? nil : event
        default:
            state.follow(event, in: window)
            return event
        }
    }
}

extension CaptureState {
    // Before the menus: keys meant for another app reach neither the guest nor ⌘W, ⌘R or ⇧⌘R (ADR-0074). AppKit hands
    // key events to the key window's first responder whatever window they name.
    @MainActor func drops(_ event: NSEvent, for window: NSWindow) -> Bool {
        dropsKeys && (event.window === window || window.isKeyWindow || (event.window == nil && NSApp.isActive))
    }

    // The paused overlay's Resume is a child window's.
    @MainActor mutating func follow(_ mouseDown: NSEvent, in window: NSWindow) {
        if mouseDown.window === window || mouseDown.window?.parent === window {
            self.mouseDown(inKeyWindow: window.isKeyWindow)
        }
    }
}
