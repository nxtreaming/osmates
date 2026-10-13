import AppKit
import OSMatesDomain
import OSMatesPresentation

// A local monitor, so that captured keys reach the display view's input past the menus (ADR-0048).
@MainActor
final class InputCapture {
    private weak var window: MachineWindow?
    private let container: DisplayContainerView
    private let input: any DisplayInput
    private var router: KeyRouter<NSEvent>
    private(set) var state = CaptureState()
    private var monitor: Any?
    private var voiceOver: NSKeyValueObservation?
    // A mouse-down that made the window key, whose release and drags go nowhere either.
    private var swallowsClick = false

    var changed: ((CaptureState.Change) -> Void)?

    init(window: MachineWindow, container: DisplayContainerView, input: any DisplayInput, holdsCommand: Bool) {
        self.window = window
        self.container = container
        self.input = input
        router = KeyRouter(
            holdsCommand: holdsCommand, watchesReleaseChord: !NSWorkspace.shared.isVoiceOverEnabled)
        monitor = NSEvent.addLocalMonitorForEvents(matching: Self.events) { [weak self] event in
            self?.handle(event) ?? event
        }
        voiceOver = NSWorkspace.shared.observe(\.isVoiceOverEnabled) { [weak self] workspace, _ in
            let enabled = workspace.isVoiceOverEnabled
            Task { @MainActor in self?.router.watchesReleaseChord = !enabled }
        }
    }

    func end() {
        monitor.map(NSEvent.removeMonitor)
        monitor = nil
        voiceOver = nil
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
        window.makeKeyAndOrderFront(nil)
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
        if change == .released {
            input.release(router.captureEnded())
        }
        if change != .none {
            changed?(change)
        }
    }

    // MARK: - Events

    private func handle(_ event: NSEvent) -> NSEvent? {
        guard let window, event.window === window, !input.isRedelivered(event) else { return event }
        switch event.type {
        case .keyDown, .keyUp, .flagsChanged:
            guard state.isCaptured else {
                // A display that keeps the focus while its machine starts, pauses or stops takes no keys.
                guard window.firstResponder === container.displayView else { return event }
                if event.type == .keyDown {
                    _ = NSApp.mainMenu?.performKeyEquivalent(with: event)
                }
                return nil
            }
            guard let key = Self.routed(event) else { return event }
            let outcome = router.route(key, event)
            _ = input.deliver(outcome.steps, pointer: nil)
            if outcome.releasesKeyboard {
                release()
            }
            return nil
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            guard container.showsDisplay(at: event.locationInWindow) else { return event }
            guard window.isKeyWindow else {
                swallowsClick = true
                window.makeKeyAndOrderFront(nil)
                return nil
            }
            if state.clickCaptures {
                _ = window.makeFirstResponder(container.displayView)
            }
            return pointer(event)
        case .scrollWheel:
            guard container.showsDisplay(at: event.locationInWindow) else { return event }
            return pointer(event)
        default:
            if swallowsClick {
                if [.leftMouseUp, .rightMouseUp, .otherMouseUp].contains(event.type) {
                    swallowsClick = false
                }
                return nil
            }
            return input.passes(event)
        }
    }

    private func pointer(_ event: NSEvent) -> NSEvent? {
        guard state.isCaptured else { return input.passes(event) }
        return input.deliver(router.route(.pointer, event).steps, pointer: event)
    }

    private static func routed(_ event: NSEvent) -> KeyRouter<NSEvent>.Event? {
        switch event.type {
        case .keyDown: return .keyDown(code: event.keyCode, isRepeat: event.isARepeat)
        case .keyUp: return .keyUp(code: event.keyCode)
        case .flagsChanged:
            let flags = event.modifierFlags
            let key = MacKeyCodes.key(for: event.keyCode)
            // Hardware events tell the left key from the right one; an event without that says only whether a key of
            // the kind is down.
            let isDown: Bool =
                if event.keyCode == MacKeyCodes.capsLock {
                    flags.contains(.capsLock)
                } else if event.keyCode == MacKeyCodes.function {
                    flags.contains(.function)
                } else if let device = key.flatMap(MacKeyCodes.deviceFlag(of:)), flags.rawValue & deviceFlags != 0 {
                    flags.rawValue & device != 0
                } else {
                    key?.modifier.map { flags.contains(flag(of: $0)) } ?? false
                }
            return .modifier(code: event.keyCode, isDown: isDown)
        default: return nil
        }
    }

    private static let deviceFlags = Key.allCases.compactMap(MacKeyCodes.deviceFlag(of:)).reduce(0, |)

    private static func flag(of modifier: KeyModifier) -> NSEvent.ModifierFlags {
        switch modifier {
        case .shift: .shift
        case .control: .control
        case .option: .option
        case .command: .command
        }
    }
}
