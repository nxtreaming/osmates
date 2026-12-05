import AppKit
import OSMatesApplication
import OSMatesDomain
import OSMatesInterface
import OSMatesPlatform
import OSMatesPresentation
import OSMatesScanout

// A machine's display after the first, in a window of its own with the machine window's toolbar, whose items and the
// menus act on the machine through that window's controller (ADR-0188). The guest is one desktop across the machine's
// windows: the view takes the person's pointer once the guest agent reported the layout, and the keyboard follows the
// machine's capture. The window asks the guest for its own size, at its screen's scale where the desktop scales each
// display, and opens on the screen it was last on (ADR-0226).
final class DisplayWindowController: NSWindowController, NSWindowDelegate {
    let index: Int
    let displayWindow: MachineWindow
    let container: DisplayContainerView
    let source: DisplayWindowSource
    private weak var machine: MachineWindowController?
    private let sizer: DisplayWindowSizer
    // The frame and the screen the person gave the window, which a size the guest shows by itself, as its console
    // does while it starts or shuts down, changes for the run alone.
    private let frameName: String
    private let screenMemory: ScreenMemory
    private var isFullScreen = false
    // Whether the window had a frame of its own, which asks the guest once for that size when the display first shows.
    private var hasSavedFrame = false
    private var hasShown = false
    // While the Mac's displays change, AppKit's moves are not the person's; nor are the ones it makes before the change's
    // notice comes, while the screens differ from those of the last settled change, nor Full Screen on All Displays'.
    private var screensChanging = false
    private var placing = false
    // A window hidden in full screen while the machine runs leaves it first, so that its Space goes with it.
    private var hidesOutOfFullScreen = false
    private var settledScreens = ScreenMemory.screens
    // The person closed the window.
    var closed: (Int) -> Void = { _ in }

    init(source: DisplayWindowSource, machine: MachineWindowController) {
        index = source.index
        self.source = source
        self.machine = machine
        let spec = machine.model.spec
        let size = machine.model.report.display ?? spec.display ?? DisplaySpec(width: 1024, height: 768)
        let window = MachineWindow(
            contentRect: .zero, styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered,
            defer: false)
        displayWindow = window
        container = DisplayContainerView(
            displaying: source.view, focusing: source.focusView, width: size.width, height: size.height,
            machineName: machine.model.name)
        let frameName = "OSMates machine \(spec.id) display \(source.index)"
        self.frameName = frameName
        screenMemory = ScreenMemory(key: "\(frameName) screen")
        let model = machine.model
        let index = source.index
        sizer = DisplayWindowSizer(
            window: window,
            sizing: DisplayWindowSizing(
                display: size, engine: spec.boot.engine, system: spec.guestSystem,
                screenScale: Int((window.screen ?? NSScreen.main)?.backingScaleFactor ?? 1),
                scaling: Self.scaling(machine: size.scale, units: model.report.desktopUnits)),
            screens: ScreenParameterChanges(), ask: { await model.windowAsks(for: $0, on: index) })
        super.init(window: window)
        window.title = MachineWindowWords.displayTitle(machine: model.name, display: index)
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.delegate = self
        window.toolbarStyle = .unified
        window.toolbar = machine.makeToolbar()
        window.contentView = container
        window.initialFirstResponder = source.focusView
        hasSavedFrame = window.setFrameUsingName(frameName)
        screenMemory.restore(window)
        sizer.open(fittingFirst: !hasSavedFrame)
        sizer.screensBegan = { [weak self] in self?.screensChanging = true }
        sizer.screensSettled = { [weak self] in self?.screensSettled() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    // With Retina, a display draws at its screen's scale where the desktop scales each display, and at the machine's
    // on X11, which has one scale; without, at 1 (ADR-0226). Before the agent reports, the desktop is taken to scale
    // each.
    static func scaling(machine scale: Int, units: DesktopLayout.Units?) -> DisplayWindowSizing.Scaling {
        units == .pixels ? .fixed(scale) : .screen(limit: scale)
    }

    // The machine's report: the desktop's units, which say how the display scales.
    func machineChanged(_ report: MachineReport, machineScale: Int) {
        sizer.scalingChanged(to: Self.scaling(machine: machineScale, units: report.desktopUnits))
    }

    func machineRenamed(_ name: String) {
        displayWindow.title = MachineWindowWords.displayTitle(machine: name, display: index)
        container.machineName = name
    }

    // Each size the guest draws the display at, and its scale. The first asks the guest for the window's own size when
    // the window has one, and otherwise sizes the window to the display.
    func shows(_ display: DisplaySpec) {
        container.displaySize = (display.width, display.height)
        if hasShown {
            sizer.shows(display)
        } else {
            hasShown = true
            sizer.takesFirst(display, keepingFrame: hasSavedFrame)
        }
        machine?.displayWindowMoved(self)
    }

    func show() {
        hidesOutOfFullScreen = false
        window?.orderFront(nil)
        machine?.displayWindowMoved(self)
    }

    func hide(leavingFullScreen: Bool = true) {
        if leavingFullScreen, displayWindow.styleMask.contains(.fullScreen) {
            hidesOutOfFullScreen = true
            displayWindow.toggleFullScreen(nil)
            return
        }
        window?.orderOut(nil)
        machine?.displayWindowMoved(self)
    }

    var displaySizer: DisplayWindowSizer {
        sizer
    }

    // Full Screen on All Displays puts the window on its screen, and back at its end (ADR-0226).
    func place(_ frame: NSRect) {
        placing = true
        defer { placing = false }
        displayWindow.setFrame(frame, display: true)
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
        case .everyDisplayWaitsForAgent: MachineWindowWords.pointerWaitsForAgentOnEveryDisplay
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

    // The window set hides it, out of full screen first.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if !sender.styleMask.contains(.fullScreen) {
            sender.orderOut(nil)
        }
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

    func windowWillEnterFullScreen(_ notification: Notification) {
        isFullScreen = true
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        machine?.displayWindowFullScreenChanged()
        machine?.displayWindowMoved(self)
        sizer.fullScreenChanged()
        machine?.allDisplays?.windowEntered(index)
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        isFullScreen = false
        machine?.displayWindowFullScreenChanged()
        machine?.displayWindowMoved(self)
        sizer.fullScreenChanged()
        machine?.allDisplays?.windowExited(index)
        if hidesOutOfFullScreen {
            hidesOutOfFullScreen = false
            hide()
        }
    }

    func windowDidFailToEnterFullScreen(_ window: NSWindow) {
        isFullScreen = false
        machine?.allDisplays?.windowFailedToEnter(index)
    }

    func window(
        _ window: NSWindow, willUseFullScreenPresentationOptions proposedOptions: NSApplication.PresentationOptions = []
    ) -> NSApplication.PresentationOptions {
        machine?.fullScreenOptions ?? proposedOptions
    }

    // MARK: - Size and screen (ADR-0044, ADR-0170, ADR-0226)

    func windowWillStartLiveResize(_ notification: Notification) {
        sizer.liveResizeStarted()
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        sizer.liveResizeEnded()
        rememberFrame()
    }

    func windowDidResize(_ notification: Notification) {
        sizer.contentChanged()
        rememberFrame()
        machine?.displayWindowMoved(self)
    }

    func windowDidChangeBackingProperties(_ notification: Notification) {
        sizer.backingChanged()
    }

    func windowDidMove(_ notification: Notification) {
        rememberFrame()
        machine?.displayWindowMoved(self)
    }

    func windowDidChangeScreen(_ notification: Notification) {
        rememberFrame()
    }

    func windowDidMiniaturize(_ notification: Notification) {
        machine?.displayWindowMoved(self)
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        machine?.displayWindowMoved(self)
    }

    // The person's changes only: not the window following a size the guest shows, nor what AppKit does while the Mac's
    // displays change or in full screen.
    private func rememberFrame() {
        guard !sizer.isResizing, !placing, !screensChanging, ScreenMemory.screens == settledScreens, !isFullScreen,
            displayWindow.isVisible, !displayWindow.styleMask.contains(.fullScreen)
        else { return }
        displayWindow.saveFrame(usingName: frameName)
        screenMemory.save(displayWindow)
    }

    // A screen that came back takes its window back, unless the person moved it since.
    private func screensSettled() {
        screensChanging = false
        settledScreens = ScreenMemory.screens
        if let window, !window.styleMask.contains(.fullScreen) {
            screenMemory.restore(window)
        }
        machine?.displayWindowMoved(self)
    }
}
