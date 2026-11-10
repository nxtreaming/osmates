import AVFoundation
import AppKit
import OSMatesDomain
import OSMatesInterface
import OSMatesPlatform
import OSMatesPresentation
import SwiftUI

// The view's video in an AVSampleBufferDisplayLayer, which SwiftUI has no view for. Flipped, so its points run from
// the top left as the display's pixels do.
@MainActor
final class RemoteDisplayView: NSView {
    let videoLayer = AVSampleBufferDisplayLayer()
    var focusChanged: ((Bool) -> Void)?
    var windowChanged: ((NSWindow?) -> Void)?
    var boundsChanged: ((NSRect) -> Void)?
    private var tracking: NSTrackingArea?

    override init(frame: NSRect) {
        super.init(frame: frame)
        videoLayer.videoGravity = .resizeAspect
        layer = videoLayer
        wantsLayer = true
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityIdentifier("remoteMachine.display")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func becomeFirstResponder() -> Bool {
        focusChanged?(true)
        return true
    }

    override func resignFirstResponder() -> Bool {
        focusChanged?(false)
        return true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        windowChanged?(window)
    }

    override func layout() {
        super.layout()
        boundsChanged?(bounds)
    }

    // Moves reach the capture while the window is key.
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking {
            removeTrackingArea(tracking)
        }
        let area = NSTrackingArea(
            rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }
}

struct RemoteDisplay: NSViewRepresentable {
    let view: RemoteDisplayView
    let help: String

    func makeNSView(context: Context) -> RemoteDisplayView {
        view.toolTip = help
        view.setAccessibilityLabel(help)
        return view
    }

    func updateNSView(_ view: RemoteDisplayView, context: Context) {
        view.toolTip = help
    }
}

// The window's capture as the machine window's: a click into the display captures the keyboard, Control-Option or
// leaving the window releases it, and keys go through KeyRouter by place (ADR-0048, ADR-0174). Pointer input goes over
// the display while the window is key; the click that makes it key only does that.
@MainActor
final class RemoteInputCapture {
    private weak var view: RemoteDisplayView?
    private weak var window: NSWindow?
    private let model: RemoteMachineModel
    private var router: KeyRouter<NSEvent>
    private var state = CaptureState()
    private var monitor: LocalEventMonitor?
    private var observers: [any NSObjectProtocol] = []
    private var voiceOver: NSKeyValueObservation?
    private var lastPoint: NSPoint?

    // A trackpad's pixels a scroll notch takes, as the browser's view counts them.
    static let pixelsPerNotch = 40.0

    init(view: RemoteDisplayView, model: RemoteMachineModel) {
        self.view = view
        self.model = model
        let system = model.machine.system
        router = KeyRouter(
            style: ShortcutProfile.effective(nil, for: system), system: system,
            watchesReleaseChord: !NSWorkspace.shared.isVoiceOverEnabled)
        monitor = LocalEventMonitor(matching: Self.events, owner: self) { capture, event in capture.handle(event) }
        voiceOver = NSWorkspace.shared.observe(\.isVoiceOverEnabled) { [weak self] workspace, _ in
            let enabled = workspace.isVoiceOverEnabled
            Task { @MainActor in self?.router.watchesReleaseChord = !enabled }
        }
        view.focusChanged = { [weak self] focused in
            guard let self else { return }
            apply(state.focusChanged(displayHasFocus: focused))
        }
        view.windowChanged = { [weak self] window in self?.follow(window) }
        view.boundsChanged = { [weak model] bounds in
            model?.bounds = ViewRect(x: 0, y: 0, width: bounds.width, height: bounds.height)
        }
        model.onStall = { [weak self] in self?.release() }
        follow(view.window)
    }

    var releasesWithChord: Bool { router.watchesReleaseChord }

    func end() {
        monitor?.remove()
        monitor = nil
        voiceOver = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        apply(state.machineChanged(takesInput: false))
    }

    // Control-Option, or input that could no longer land.
    func release() {
        let change = state.personReleases()
        _ = window?.makeFirstResponder(nil)
        apply(change)
    }

    private func follow(_ window: NSWindow?) {
        observers.forEach(NotificationCenter.default.removeObserver)
        self.window = window
        guard let window else {
            observers = []
            return
        }
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) {
                [weak self] _ in
                MainActor.assumeIsolated { self?.keyChanged(true) }
            },
            center.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) {
                [weak self] _ in
                MainActor.assumeIsolated { self?.keyChanged(false) }
            },
            // A menu's tracking takes the releases of what the guest holds, so they go up there now.
            center.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) {
                [weak self] _ in
                MainActor.assumeIsolated { self?.letGo(self?.router.trackingBegan()) }
            },
        ]
        keyChanged(window.isKeyWindow)
    }

    private func keyChanged(_ isKey: Bool) {
        apply(state.keyChanged(windowIsKey: isKey))
    }

    private func apply(_ change: CaptureState.Change) {
        if case .released = change {
            letGo(router.captureEnded())
        }
    }

    private func letGo(_ held: HeldInput?) {
        guard let held else { return }
        for key in held.keys {
            model.key(.up(key))
        }
        for button in held.buttons {
            let place = lastPoint ?? .zero
            model.pointer(.release(button), x: place.x, y: place.y)
        }
    }

    private static let events: NSEvent.EventTypeMask = [
        .keyDown, .keyUp, .flagsChanged, .leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseDown,
        .rightMouseUp, .rightMouseDragged, .otherMouseDown, .otherMouseUp, .otherMouseDragged, .scrollWheel,
        .mouseMoved,
    ]

    private func handle(_ event: NSEvent) -> NSEvent? {
        guard let window, let view else { return event }
        apply(state.machineChanged(takesInput: model.takesInput))
        switch event.type {
        case .keyDown, .keyUp, .flagsChanged:
            guard state.isCaptured, event.window === window || window.isKeyWindow else { return event }
            let key = MacKeyEvent(event)
            let outcome = router.route(Self.routed(key), event, macModifiers: key.modifierKeys)
            for step in outcome.steps {
                switch step {
                case .key(let transition, _): model.key(transition)
                case .menus(let event): _ = NSApp.mainMenu?.performKeyEquivalent(with: event)
                // A key no Key names has no place to send.
                case .pass, .pointer: break
                }
            }
            if outcome.releasesKeyboard {
                release()
            }
            return nil
        default:
            guard event.window === window else { return event }
            let point = view.convert(event.locationInWindow, from: nil)
            let over = view.bounds.contains(point)
            switch event.type {
            case .leftMouseDown, .rightMouseDown, .otherMouseDown:
                state.mouseDown(inKeyWindow: window.isKeyWindow)
                guard over, window.isKeyWindow, let button = MacButtonEvent.button(of: event) else { return event }
                if state.clickCaptures {
                    _ = window.makeFirstResponder(view)
                }
                lastPoint = point
                model.pointer(.press(button), x: point.x, y: point.y)
                return nil
            case .leftMouseUp, .rightMouseUp, .otherMouseUp:
                guard let button = MacButtonEvent.button(of: event), lastPoint != nil else { return event }
                router.buttonUp(button)
                model.pointer(.release(button), x: point.x, y: point.y)
                return over ? nil : event
            case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .mouseMoved:
                guard window.isKeyWindow, over || event.type != .mouseMoved else { return event }
                lastPoint = point
                model.pointer(.move, x: point.x, y: point.y)
                return over ? nil : event
            case .scrollWheel:
                guard over, window.isKeyWindow else { return event }
                let unit = event.hasPreciseScrollingDeltas ? Self.pixelsPerNotch : 1
                model.pointer(
                    .scroll(deltaX: -event.scrollingDeltaX / unit, deltaY: -event.scrollingDeltaY / unit),
                    x: point.x, y: point.y)
                return nil
            default:
                return event
            }
        }
    }

    private static func routed(_ key: MacKeyEvent) -> KeyRouter<NSEvent>.Event {
        guard let named = key.key else { return .unnamed }
        switch key.event.type {
        case .keyDown: return .keyDown(named, isRepeat: key.event.isARepeat, characters: key.commandCharacters)
        case .keyUp: return .keyUp(named)
        default: return named.modifier != nil || named == .capsLock ? .modifier(named, isDown: key.isDown) : .unnamed
        }
    }
}
