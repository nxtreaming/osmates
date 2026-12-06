import AppKit
import OSMatesDomain
import OSMatesPlatform
import OSMatesPresentation
import os

// A local monitor, so that captured keys reach the display view's input past the menus (ADR-0048), and only through
// the router, which lets go of everything the guest holds of the person's when capture ends (ADR-0054). The guest is
// one desktop across the machine's windows, one for each display: capture follows whichever of them is key, with one
// router and one release chord, and ends when none is (ADR-0226).
@MainActor
final class InputCapture {
    // The machine's window first, then each of its other displays' windows.
    private struct Surface {
        weak var window: MachineWindow?
        let container: DisplayContainerView
        let input: any DisplayInput
    }

    private var surfaces: [Surface]
    private var window: MachineWindow? { surfaces[0].window }
    private var container: DisplayContainerView { surfaces[0].container }
    private var input: any DisplayInput { surfaces[0].input }
    private var router: KeyRouter<NSEvent>
    private var shared = SharedControl()
    private(set) var state: CaptureState
    private var monitor: LocalEventMonitor?
    private var voiceOver: NSKeyValueObservation?
    // While captured: a modifier's release that went to another event loop shows in the Mac's state only.
    private var watch: Timer?
    private var goneBefore: Set<Key> = []
    // A menu's tracking and a window drag, whose own event loops take releases.
    private var tracking: [any NSObjectProtocol] = []
    // Whether the view holds the pointer for the relative mouse (ADR-0113).
    private var pointerHeld = false
    // A Control-click made the right button's, its drags and release too until the release (ADR-0113).
    private var secondaryPress = false

    var changed: ((CaptureState.Change) -> Void)?
    // Agents' input never comes through here (ADR-0077 point 9).
    var personUsed: (() -> Void)?

    static let watchInterval: TimeInterval = 0.25
    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "agent-pointer")

    // Unattended, the window opened without the person's request and waits for them (ADR-0074).
    init(
        window: MachineWindow, container: DisplayContainerView, input: any DisplayInput, style: ShortcutProfile?,
        system: GuestOperatingSystem?, attended: Bool
    ) {
        surfaces = [Surface(window: window, container: container, input: input)]
        state = CaptureState(attended: attended)
        router = KeyRouter(
            style: style, system: system, watchesReleaseChord: !NSWorkspace.shared.isVoiceOverEnabled)
        monitor = LocalEventMonitor(matching: Self.events, owner: self) { capture, event in capture.handle(event) }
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

    // Another display's window of the machine, whose keys and pointer the same capture takes.
    func add(window: MachineWindow, container: DisplayContainerView, input: any DisplayInput) {
        surfaces.append(Surface(window: window, container: container, input: input))
        window.firstResponderChanged = { [weak self] _ in self?.focusChanged() }
        tracking.append(
            NotificationCenter.default.addObserver(
                forName: NSWindow.willMoveNotification, object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.trackingBegan() }
            })
        container.isCaptured = state.isCaptured
        if shared.isWatching {
            input.watch(true, in: container)
        }
    }

    private func surface(of window: NSWindow?) -> Surface? {
        surfaces.first { $0.window != nil && $0.window === window }
    }

    private var keySurface: Surface? {
        surfaces.first { $0.window?.isKeyWindow == true }
    }

    // A click into one of the machine's windows while another is key reaches the guest too: it is one desktop.
    func anotherWindowIsKey(than window: NSWindow?) -> Bool {
        surfaces.contains { $0.window !== window && $0.window?.isKeyWindow == true }
    }

    var windows: [NSWindow] {
        surfaces.compactMap(\.window)
    }

    func end() {
        monitor?.remove()
        monitor = nil
        voiceOver = nil
        tracking.forEach(NotificationCenter.default.removeObserver)
        tracking = []
        apply(state.machineChanged(takesInput: false))
    }

    private static let events: NSEvent.EventTypeMask = [
        .keyDown, .keyUp, .flagsChanged, .leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseDown,
        .rightMouseUp, .rightMouseDragged, .otherMouseDown, .otherMouseUp, .otherMouseDragged, .scrollWheel,
        .mouseMoved, .magnify, .rotate, .swipe, .smartMagnify, .gesture, .pressure, .tabletPoint, .tabletProximity,
    ]

    // MARK: - An agent drives (ADR-0085)

    var isWatching: Bool { shared.isWatching }

    // An agent that starts to drive ends the pointer's hold first (ADR-0113).
    func watchAgent() {
        guard !shared.isWatching else { return }
        apply(state.watchingBegan())
        var lifted = router.watch()
        lifted.buttons += shared.watchingBegan().filter { !lifted.buttons.contains($0) }
        input.release(lifted)
        for surface in surfaces {
            surface.input.watch(true, in: surface.container)
        }
    }

    // The modifiers the person holds go down in the guest, so their next key has them; a hold the person asked for
    // meanwhile starts.
    func stopWatchingAgent() {
        guard shared.isWatching else { return }
        let held = router.takeOver(stillDown: MacKeyEvent.modifierKeys(of: NSEvent.modifierFlags))
        shared.watchingEnded()
        let change = state.watchingEnded()
        for surface in surfaces {
            surface.input.watch(false, in: surface.container)
        }
        if state.isCaptured, !held.isEmpty {
            _ = input.deliver(held.map { .key(.down($0), nil) }, pointer: nil)
        }
        apply(change)
    }

    // MARK: - What capture follows

    var pasteIsTheMacs: Bool {
        get { router.pasteIsTheMacs }
        set { router.pasteIsTheMacs = newValue }
    }

    // ⌃⌘P reaches I/O > Capture Pointer while the keyboard is captured.
    var capturesPointer: Bool {
        get { router.capturePointerIsTheMacs }
        set { router.capturePointerIsTheMacs = newValue }
    }

    // A change applies at the next Command press.
    var style: ShortcutProfile? {
        get { router.style }
        set { router.style = newValue }
    }

    func firstResponderChanged(_ responder: NSResponder?) {
        focusChanged()
    }

    // The key window's display has the focus, or the machine window's while none is key.
    private func focusChanged() {
        let surface = keySurface ?? surfaces[0]
        apply(state.focusChanged(displayHasFocus: surface.window?.firstResponder === surface.container.focusView))
    }

    // One of the machine's windows became key or resigned. A key that moves between them resigns one before the other
    // becomes key, so a resign is judged once both happened; the display that captured keeps the focus in its sibling.
    func windowKeyChanged(_ isKey: Bool) {
        guard isKey else {
            DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.followKey() } }
            return
        }
        followKey()
    }

    private func followKey() {
        if let key = keySurface, state.displayHasFocus, let window = key.window,
            window.firstResponder !== key.container.focusView
        {
            _ = window.makeFirstResponder(key.container.focusView)
        }
        apply(state.keyChanged(windowIsKey: keySurface != nil))
        focusChanged()
    }

    func machineChanged(takesInput: Bool) {
        apply(state.machineChanged(takesInput: takesInput))
    }

    // I/O > Capture Keyboard, in whichever of the machine's windows is key.
    func capture() {
        let surface = keySurface ?? surfaces[0]
        guard let window = surface.window else { return }
        state.personCame()
        window.makeKeyAndOrderFront(nil)
        _ = window.makeFirstResponder(surface.container.focusView)
    }

    // A click on the Dock icon.
    func personCame() {
        state.personCame()
    }

    // osmatesd's showWindow: a window the person had not come to yet gives the display the focus, true when it does.
    // The state page in the display's place keeps it then, so that its keys reach the page.
    func shownForThePerson() -> Bool {
        guard state.shownForThePerson(), let window else { return false }
        if container.page == nil {
            _ = window.makeFirstResponder(container.focusView)
        }
        return true
    }

    // I/O > Release Keyboard, and the chord.
    func release() {
        let change = state.personReleases()
        let surface = keySurface ?? surfaces[0]
        _ = surface.window?.makeFirstResponder(surface.container)
        apply(change)
    }

    // I/O > Capture Pointer and ⌃⌘P: the keyboard is captured too.
    func capturePointer() {
        guard let window else { return }
        let change = state.personCapturesPointer()
        window.makeKeyAndOrderFront(nil)
        _ = window.makeFirstResponder(container.focusView)
        apply(change)
    }

    // I/O > Release Pointer: the keyboard stays captured.
    func releasePointer() {
        apply(state.personReleasesPointer())
    }

    private func apply(_ change: CaptureState.Change) {
        var change = change
        if !followPointer(), case .pointerHeld = change {
            change = .captured(announces: false)
        }
        for surface in surfaces {
            surface.container.isCaptured = state.isCaptured
        }
        switch change {
        case .captured, .pointerHeld:
            startWatchingModifiers()
        case .released:
            stopWatchingModifiers()
            input.release(router.captureEnded())
        case .pointerReleased, .none:
            break
        }
        if change != .none {
            changed?(change)
        }
    }

    // The view holds the pointer as the state says; a hold the view cannot begin, without a display, ends the request
    // and returns false.
    private func followPointer() -> Bool {
        let wanted = state.holdsPointer
        var began = true
        if wanted != pointerHeld {
            began = input.holdPointer(wanted) || !wanted
            if began {
                pointerHeld = wanted
            } else {
                _ = state.personReleasesPointer()
            }
        }
        router.pointerIsHeld = pointerHeld
        container.holdsPointer = pointerHeld
        return began
    }

    // MARK: - Events

    private func handle(_ event: NSEvent) -> NSEvent? {
        guard window != nil else { return event }
        switch event.type {
        case .keyDown, .keyUp, .flagsChanged:
            guard !input.isRedelivered(event) else { return event }
            if surfaces.contains(where: { $0.window.map { state.drops(event, for: $0) } ?? false }) {
                return nil
            }
            // AppKit hands key events to the key window's first responder whatever window they name.
            guard
                surfaces.contains(where: {
                    $0.window != nil && (event.window === $0.window || $0.window?.isKeyWindow == true)
                })
            else { return event }
            guard state.isCaptured else {
                // A display that keeps the focus while its machine starts, pauses or stops takes no keys.
                let surface = keySurface ?? surfaces[0]
                guard surface.window?.firstResponder === surface.container.focusView else { return event }
                if event.type == .keyDown {
                    _ = NSApp.mainMenu?.performKeyEquivalent(with: event)
                }
                return nil
            }
            let key = MacKeyEvent(event)
            let outcome = router.route(Self.routed(key), event, macModifiers: key.modifierKeys)
            if outcome.isTouch {
                touched()
            }
            _ = input.deliver(outcome.steps, pointer: nil)
            if outcome.releasesKeyboard {
                release()
            }
            return nil
        default:
            if [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(event.type) {
                for surface in surfaces {
                    if let window = surface.window {
                        state.follow(event, in: window)
                    }
                }
            }
            guard let surface = surface(of: event.window), let window = surface.window else { return event }
            let redelivered = surface.input.isRedelivered(event)
            if pointerHeld, window === self.window, Self.mouseEvents.contains(event.type) {
                guard container.showsDisplay(at: event.locationInWindow) else {
                    input.recentrePointer()
                    return nil
                }
                if Self.motionEvents.contains(event.type) {
                    _ = input.deliver(router.route(.motion, event).steps, pointer: nil)
                }
            }
            let secondaryClick = redelivered ? nil : secondary(event, in: window, surface.container)
            let event = secondaryClick?.event ?? event
            guard let routed = pointerEvent(event, in: window, surface.container) else { return event }
            switch shared.route(routed, redelivered: redelivered) {
            case .drop:
                return nil
            case .activate:
                personUsed?()
                bringUp(window)
                return nil
            case .takeControl(let activates):
                touched()
                if activates {
                    bringUp(window)
                } else if case .press = routed, state.clickCaptures {
                    _ = window.makeFirstResponder(surface.container.focusView)
                }
                return nil
            case .pass(let counts):
                if counts {
                    personUsed?()
                }
                return redelivered
                    ? event : passed(event, routed, secondaryClick: secondaryClick?.pressModifiers, on: surface)
            }
        }
    }

    // The press that makes the window key never reaches AppKit, which would have activated the app with it: an
    // inactive app's window stays unkey unless we activate it ourselves.
    private func bringUp(_ window: NSWindow) {
        if !NSApp.isActive {
            NSApp.activate()
        }
        window.makeKeyAndOrderFront(nil)
    }

    private func touched() {
        if shared.isWatching {
            Self.logger.debug("took control")
        }
        personUsed?()
    }

    // The routing from before agents drove (ADR-0048). `secondaryClick`, a Control-click's own modifier keys.
    private func passed(
        _ event: NSEvent, _ routed: SharedControl.Event, secondaryClick: Set<Key>?, on surface: Surface
    ) -> NSEvent? {
        switch routed {
        case .press(_, overDisplay: false, _), .scroll(overDisplay: false, _, _, _, _):
            return event
        case .press:
            if state.clickCaptures {
                _ = surface.window?.makeFirstResponder(surface.container.focusView)
            }
            if let modifiers = secondaryClick {
                return pointer(event, .secondaryClick, macModifiers: modifiers, on: surface)
            }
            return pointer(event, .pointer(MacButtonEvent.button(of: event)), on: surface)
        case .scroll:
            return pointer(event, .pointer(nil), on: surface)
        case .release(let button):
            if let button {
                router.buttonUp(button)
            }
            return surface.input.passes(event)
        case .drag:
            return surface.input.passes(event)
        case .move, .gesture, .other:
            return event
        }
    }

    // A press in one of the machine's windows while another is key counts as in the key window: the guest is one
    // desktop, so the click that moves between them clicks (ADR-0226).
    private func pointerEvent(_ event: NSEvent, in window: NSWindow, _ container: DisplayContainerView)
        -> SharedControl.Event?
    {
        let overDisplay = container.showsDisplay(at: event.locationInWindow)
        switch event.type {
        case .mouseMoved:
            return .move(overDisplay: overDisplay)
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            let isKey = window.isKeyWindow || anotherWindowIsKey(than: window)
            return .press(MacButtonEvent.button(of: event), overDisplay: overDisplay, windowIsKey: isKey)
        case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            return .drag(MacButtonEvent.button(of: event))
        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            return .release(MacButtonEvent.button(of: event))
        case .scrollWheel:
            return .scroll(
                overDisplay: overDisplay, phase: Self.phase(event.phase), momentum: Self.phase(event.momentumPhase),
                moves: event.scrollingDeltaX != 0 || event.scrollingDeltaY != 0, at: event.timestamp)
        case .magnify, .rotate, .swipe, .smartMagnify:
            return .gesture(overDisplay: overDisplay, phase: Self.phase(event.phase), at: event.timestamp)
        // `.gesture` is a trackpad's touches, which a finger moving the pointer sends too.
        case .gesture, .pressure, .tabletPoint, .tabletProximity:
            return .other(overDisplay: overDisplay)
        default:
            return nil
        }
    }

    private static func phase(_ phase: NSEvent.Phase) -> SharedControl.Phase {
        if phase.contains(.began) || phase.contains(.mayBegin) { return .began }
        if phase.contains(.ended) || phase.contains(.cancelled) { return .ended }
        if phase.contains(.changed) || phase.contains(.stationary) { return .changed }
        return .none
    }

    private func pointer(
        _ event: NSEvent, _ routed: KeyRouter<NSEvent>.Event, macModifiers: Set<Key>? = nil, on surface: Surface
    ) -> NSEvent? {
        guard state.isCaptured else { return surface.input.passes(event) }
        let outcome = router.route(routed, event, macModifiers: macModifiers ?? MacKeyEvent(event).modifierKeys)
        return surface.input.deliver(outcome.steps, pointer: event)
    }

    // In Mac Style a Control-click over the display of the key window, captured or capturing, is the right button's:
    // its press, drags and release go to AppKit as the right button's, without Control, and the press carries its own
    // modifier keys, Control among them (ADR-0113).
    private func secondary(_ event: NSEvent, in window: NSWindow, _ container: DisplayContainerView)
        -> (event: NSEvent, pressModifiers: Set<Key>?)?
    {
        switch event.type {
        case .leftMouseDown:
            secondaryPress = false
            let modifiers = MacKeyEvent(event).modifierKeys
            guard window.isKeyWindow || anotherWindowIsKey(than: window), state.isCaptured || state.clickCaptures,
                container.showsDisplay(at: event.locationInWindow), router.isSecondaryClick(eventModifiers: modifiers),
                let right = MacButtonEvent.secondary(of: event)
            else { return nil }
            secondaryPress = true
            return (right, modifiers)
        case .leftMouseDragged where secondaryPress:
            return MacButtonEvent.secondary(of: event).map { ($0, nil) }
        case .leftMouseUp where secondaryPress:
            secondaryPress = false
            return MacButtonEvent.secondary(of: event).map { ($0, nil) }
        default:
            return nil
        }
    }

    private static let mouseEvents: Set<NSEvent.EventType> = [
        .mouseMoved, .leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseDown, .rightMouseUp,
        .rightMouseDragged, .otherMouseDown, .otherMouseUp, .otherMouseDragged, .scrollWheel,
    ]
    private static let motionEvents: Set<NSEvent.EventType> = [
        .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
    ]

    private static func routed(_ key: MacKeyEvent) -> KeyRouter<NSEvent>.Event {
        guard let named = key.key else { return .unnamed }
        switch key.event.type {
        case .keyDown: return .keyDown(named, isRepeat: key.event.isARepeat, characters: key.commandCharacters)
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
    private func startWatchingModifiers() {
        watch?.invalidate()
        goneBefore = []
        watch = Timer.scheduledTimer(withTimeInterval: Self.watchInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkModifiers() }
        }
    }

    private func stopWatchingModifiers() {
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
    private var monitor: LocalEventMonitor?

    init(window: NSWindow, state: CaptureState) {
        self.window = window
        self.state = state
        monitor = LocalEventMonitor(
            matching: [.keyDown, .keyUp, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown], owner: self
        ) { keys, event in keys.handle(event) }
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

    @MainActor mutating func follow(_ mouseDown: NSEvent, in window: NSWindow) {
        if mouseDown.window === window {
            self.mouseDown(inKeyWindow: window.isKeyWindow)
        }
    }
}
