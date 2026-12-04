import AppKit
import OSMatesDomain
import OSMatesInterface
import OSMatesPresentation
import OSMatesScanout

// A machine's display after the first, in a window of its own with the machine window's toolbar, whose items and the
// menus act on the machine through that window's controller (ADR-0188). It shows the display at the guest's size,
// letterboxed. The guest is one desktop across the machine's windows: the view takes the person's pointer once the
// guest agent reported the layout, and the keyboard follows the machine's capture (ADR-0226).
final class DisplayWindowController: NSWindowController, NSWindowDelegate {
    let index: Int
    let displayWindow: MachineWindow
    let container: DisplayContainerView
    let source: DisplayWindowSource
    private weak var machine: MachineWindowController?
    private let scale: Int
    // A window without a saved frame takes the size the guest first draws at.
    private var fitsFirstSize = false
    // The person closed the window.
    var closed: (Int) -> Void = { _ in }

    init(source: DisplayWindowSource, machine: MachineWindowController) {
        index = source.index
        self.source = source
        self.machine = machine
        let spec = machine.model.spec
        scale = spec.display?.scale ?? 1
        let size = spec.display ?? DisplaySpec(width: 1024, height: 768)
        let window = MachineWindow(
            contentRect: .zero, styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered,
            defer: false)
        displayWindow = window
        container = DisplayContainerView(
            displaying: source.view, focusing: source.view, width: size.width, height: size.height,
            machineName: spec.name)
        super.init(window: window)
        window.title = MachineWindowWords.displayTitle(machine: spec.name, display: index)
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.delegate = self
        window.toolbarStyle = .unified
        window.toolbar = machine.makeToolbar()
        window.contentView = container
        window.initialFirstResponder = source.view
        window.contentMinSize = NSSize(width: 320, height: 240)
        let frameName = "OSMates machine \(spec.id) display \(index)"
        fitsFirstSize = !window.setFrameUsingName(frameName)
        if fitsFirstSize {
            fit(width: size.width, height: size.height)
            window.center()
        }
        window.setFrameAutosaveName(frameName)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    // Each size the guest draws the display at; the first sizes a window with no saved frame.
    func shows(width: Int, height: Int) {
        container.displaySize = (width, height)
        if fitsFirstSize {
            fit(width: width, height: height)
            window?.center()
            fitsFirstSize = false
        }
        machine?.displayWindowMoved(self)
    }

    // The display's points at the machine's scale, fitted into 80% of the screen, as the machine's window opens.
    private func fit(width: Int, height: Int) {
        guard let window else { return }
        let points = NSSize(width: Double(width) / Double(scale), height: Double(height) / Double(scale))
        let visible = (window.screen ?? NSScreen.main)?.visibleFrame.size ?? points
        let shrink = min(1, visible.width * 0.8 / points.width, visible.height * 0.8 / points.height)
        window.setContentSize(
            NSSize(width: (points.width * shrink).rounded(), height: (points.height * shrink).rounded()))
    }

    func show() {
        window?.orderFront(nil)
        machine?.displayWindowMoved(self)
    }

    func hide() {
        window?.orderOut(nil)
        machine?.displayWindowMoved(self)
    }

    // The picture's frame on the screens, which a drag that leaves another of the machine's windows lands in while
    // the guest takes the pointer through this display; elsewhere the drag stays at the edge of its own, so that its
    // release reaches the guest.
    var hitTarget: DisplayHitTest.Target? {
        guard let window, window.isVisible, !window.isMiniaturized, source.takesPointer() else { return nil }
        let frame = window.convertToScreen(container.convert(container.displayView.frame, to: nil))
        return DisplayHitTest.Target(
            display: index, frame: frame, width: container.displaySize.width, height: container.displaySize.height)
    }

    // The first move over the display while the guest takes no pointer through it says why, once a run, in the
    // subtitle and to VoiceOver.
    func pointerRefused(_ access: DisplayPointerAccess, announces: Bool) {
        let notice = Self.notice(access)
        displayWindow.subtitle = notice
        guard announces, !notice.isEmpty else { return }
        NSAccessibility.post(
            element: displayWindow, notification: .announcementRequested,
            userInfo: [.announcement: notice, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    // A subtitle shown says the new reason, and goes once the guest takes the pointer.
    func pointerAccessChanged(_ access: DisplayPointerAccess) {
        guard !displayWindow.subtitle.isEmpty else { return }
        displayWindow.subtitle = Self.notice(access)
    }

    private static func notice(_ access: DisplayPointerAccess) -> String {
        switch access {
        case .takes: ""
        case .waitsForAgent: MachineWindowWords.pointerWaitsForAgent
        case .desktopUnreadable: MachineWindowWords.pointerOnFirstDisplayOnly
        }
    }

    // The menus' actions that this window lacks reach the machine's window, as its toolbar's do.
    override func supplementalTarget(forAction action: Selector, sender: Any?) -> Any? {
        if let machine, machine.responds(to: action) {
            return machine
        }
        return super.supplementalTarget(forAction: action, sender: sender)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.orderOut(nil)
        closed(index)
        machine?.displayWindowMoved(self)
        return false
    }

    // MARK: - The machine's capture and full screen (ADR-0226)

    func windowDidBecomeKey(_ notification: Notification) {
        machine?.displayWindowKeyChanged(true)
    }

    func windowDidResignKey(_ notification: Notification) {
        machine?.displayWindowKeyChanged(false)
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        machine?.displayWindowFullScreenChanged()
        machine?.displayWindowMoved(self)
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        machine?.displayWindowFullScreenChanged()
        machine?.displayWindowMoved(self)
    }

    func window(
        _ window: NSWindow, willUseFullScreenPresentationOptions proposedOptions: NSApplication.PresentationOptions = []
    ) -> NSApplication.PresentationOptions {
        machine?.fullScreenOptions ?? proposedOptions
    }

    func windowDidMove(_ notification: Notification) {
        machine?.displayWindowMoved(self)
    }

    func windowDidResize(_ notification: Notification) {
        machine?.displayWindowMoved(self)
    }

    func windowDidMiniaturize(_ notification: Notification) {
        machine?.displayWindowMoved(self)
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        machine?.displayWindowMoved(self)
    }
}
