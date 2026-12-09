import AppKit
import OSMatesDomain
import OSMatesHypervisor
import OSMatesPlatform
import OSMatesPresentation
import OSMatesScanout

// While the desktop is not the person's, at the lock screen, the elevation prompt, the sign-in screen or while the
// agent is silent, the whole display shows in one borderless window at the desktop's place, over the app windows and
// key (ADR-0249 point 14). Its view is another of the display's, on the same input; its keys go through a router of
// its own, as the machine window's do with the keyboard captured.
@MainActor
final class AppsOnlyDesktop {
    private let makeView: () -> any HypervisorDisplayView
    private let keys: @Sendable (KeyTransition) -> Void
    private let title: String
    private var window: DesktopWindow?
    private var monitor: LocalEventMonitor?
    private var router: KeyRouter<NSEvent>

    init(
        machineName: String, style: ShortcutProfile?, makeView: @escaping () -> any HypervisorDisplayView,
        keys: @escaping @Sendable (KeyTransition) -> Void
    ) {
        title = machineName
        self.makeView = makeView
        self.keys = keys
        router = KeyRouter(style: style, system: .windows, watchesReleaseChord: false)
        router.appsOnlyIsTheMacs = true
    }

    var style: ShortcutProfile? {
        get { router.style }
        set { router.style = newValue }
    }

    var isShown: Bool {
        window?.isVisible == true
    }

    func show(at frame: NSRect) {
        let window = window ?? make()
        window.setFrame(frame, display: true)
        window.orderFrontRegardless()
        window.makeKey()
        if monitor == nil {
            monitor = LocalEventMonitor(matching: [.keyDown, .keyUp, .flagsChanged], owner: self) { desktop, event in
                desktop.handle(event)
            }
        }
    }

    // What the router pressed in the guest goes up.
    func hide() {
        monitor?.remove()
        monitor = nil
        for key in router.captureEnded().keys {
            keys(.up(key))
        }
        window?.orderOut(nil)
    }

    func close() {
        hide()
        window?.contentView = nil
        window = nil
    }

    private func make() -> DesktopWindow {
        let view = makeView()
        // A click while an app window is key reaches the guest too: it is one desktop.
        view.hooks.takesFirstClick = { true }
        let window = DesktopWindow(
            contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
        window.title = title
        window.isReleasedWhenClosed = false
        window.isExcludedFromWindowsMenu = true
        window.collectionBehavior = [.fullScreenNone]
        window.tabbingMode = .disallowed
        window.backgroundColor = .black
        window.contentView = view
        window.initialFirstResponder = view
        self.window = window
        return window
    }

    // AppKit hands key events to the key window's first responder whatever window they name.
    private func handle(_ event: NSEvent) -> NSEvent? {
        guard let window, window.isVisible, event.window === window || window.isKeyWindow else { return event }
        let key = MacKeyEvent(event)
        let outcome = router.route(InputCapture.routed(key), event, macModifiers: key.modifierKeys)
        for step in outcome.steps {
            switch step {
            case .key(let transition, _): keys(transition)
            case .menus(let event): _ = NSApp.mainMenu?.performKeyEquivalent(with: event)
            case .pass, .pointer: break
            }
        }
        return nil
    }
}

// Borderless, yet key, as the person types their password there.
private final class DesktopWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}
