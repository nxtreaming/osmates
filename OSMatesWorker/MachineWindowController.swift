import AppKit
import OSMatesApplication
import OSMatesContracts
import OSMatesDomain
import OSMatesInterface
import OSMatesPlatform
import OSMatesPresentation
import SwiftUI
import UniformTypeIdentifiers

// Closing only hides the window: the machine keeps running, and agents still see and control it (ADR-0011).
final class MachineWindowController: NSWindowController, NSWindowDelegate, NSMenuItemValidation,
    NSToolbarItemValidation, NSMenuDelegate, MachineWindowActions
{
    let model: MachineWindowModel
    private let machineWindow: MachineWindow
    private let pasteboard: SystemPasteboard
    private var container: DisplayContainerView?
    private let input: any DisplayInput
    private var capture: InputCapture?
    // Once the machine stopped: whether the person came to the window, and its keys until they do.
    private var stoppedKeys: StoppedWindowKeys?
    private let systemShortcuts: SystemShortcuts
    private var sizing: DisplayWindowSizing
    private var settleTimer: Timer?
    // Paused, or stopped with the window kept: the state page in the display's place (ADR-0048).
    private var page: NSHostingView<MachineStatePage>?
    private var displayTakesFocusBack = false
    private var isStopped = false
    private let toolbarDelegate: MachineToolbar
    private var clipboardItem: ClipboardToolbarItem?
    private var soundItem: SoundToolbarItem?
    private var voiceOver: NSKeyValueObservation?
    private var toolbarShownBeforeFullScreen: Bool?
    private var dropStatus: String?
    private var shownDisplay: DisplaySpec?
    private var snapshotSheet: SnapshotSheet?
    // While an agent drives the machine (ADR-0077 point 12), and its pointer over the display (ADR-0085).
    private var controlAccessory: ControlAccessory?
    var agentPointer: AgentPointerOverlay? {
        didSet { followAgentPointer() }
    }
    // False for a machine started without its window, which a lease leaves closed (ADR-0071 point 13).
    var showsForLease = true
    // Once its Start has the machine running in a new worker, the window goes and hands the person over to it.
    var handOver: (_ worker: Int32) -> Void = { _ in }
    // Opens a link in the app the worker belongs to (ADR-0079).
    var openLink: (AppLink) -> Void = { _ in }

    // Unattended, the window opened without the person's request: the display area has the focus, not the display, and
    // keys go nowhere until the person comes to it (ADR-0074).
    init(
        model: MachineWindowModel, showing view: NSView, input: any DisplayInput, pasteboard: SystemPasteboard,
        systemShortcuts: SystemShortcuts, attended: Bool
    ) {
        self.model = model
        self.pasteboard = pasteboard
        self.input = input
        self.systemShortcuts = systemShortcuts
        let spec = model.spec
        let display = spec.display ?? DisplaySpec(width: 1024, height: 768)
        let window = MachineWindow(
            contentRect: .zero, styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered,
            defer: false)
        machineWindow = window
        sizing = DisplayWindowSizing(
            display: display, engine: spec.boot.engine, system: spec.guestSystem,
            screenScale: Int((window.screen ?? NSScreen.main)?.backingScaleFactor ?? 1))
        let traits = model.traits
        toolbarDelegate = MachineToolbar(
            trailing: (traits.hasClipboard ? [ClipboardToolbarItem.identifier] : [])
                + (traits.hasSound ? [SoundToolbarItem.identifier] : []),
            keysMenu: { MainMenu.sendKeysMenu(traits: traits, withStyles: true) })
        super.init(window: window)
        window.title = spec.name
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.delegate = self
        toolbarDelegate.target = self
        toolbarDelegate.makeItem = { [weak self] identifier in self?.toolbarItem(identifier) }
        let toolbar = NSToolbar(identifier: model.traits.toolbarIdentifier)
        toolbar.delegate = toolbarDelegate
        toolbar.allowsUserCustomization = true
        toolbar.autosavesConfiguration = true
        toolbar.displayMode = .iconOnly
        window.toolbarStyle = .unified
        // The toolbar changes the content size, so the window is sized after it.
        window.toolbar = toolbar

        let container = DisplayContainerView(
            displaying: view, width: display.width, height: display.height, machineName: spec.name)
        self.container = container
        window.contentView = container
        let frameName = "OSMates machine \(spec.id)"
        if !window.setFrameUsingName(frameName) {
            let screen = (window.screen ?? NSScreen.main).map { window.contentRect(forFrameRect: $0.visibleFrame).size }
            let size = sizing.openingContentSize(
                screen: screen.map { DisplayWindowSizing.Size(width: $0.width, height: $0.height) })
            window.setContentSize(NSSize(width: size.width, height: size.height))
            window.center()
        }
        window.setFrameAutosaveName(frameName)
        constrain()
        sizing.opened()

        let capture = InputCapture(
            window: window, container: container, input: input, style: model.shortcuts,
            system: model.traits.system, attended: attended)
        window.initialFirstResponder = capture.state.opensWithDisplayFocus ? view : container
        capture.changed = { [weak self] change in self?.captureChanged(change) }
        capture.personUsed = { [weak model] in
            guard let model else { return }
            Task { await model.personUsedWindow() }
        }
        self.capture = capture
        window.firstResponderChanged = { [weak capture] responder in capture?.firstResponderChanged(responder) }
        // VoiceOver takes the release chord, so the window words the menu's way instead (ADR-0048).
        voiceOver = NSWorkspace.shared.observe(\.isVoiceOverEnabled) { [weak self] _, _ in
            Task { @MainActor in self?.captureCueChanged() }
        }
        observeModel()
        modelChanged()
        captureCueChanged()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    // Without `activating`, the window comes forward without taking the focus from the app the person is using.
    func show(activating: Bool) {
        if activating {
            machineWindow.makeKeyAndOrderFront(nil)
        } else {
            machineWindow.orderFront(nil)
        }
        followAgentPointer()
        let model = model
        Task { await model.windowShown() }
    }

    // osmatesd's showWindow, for the library's Show Window and Start and a stopped window's Start. A paused machine's
    // display takes the focus with the resume.
    func personAskedForTheWindow() {
        if capture?.shownForThePerson() == true, page != nil {
            displayTakesFocusBack = true
        }
        stoppedKeys?.personCame()
    }

    // A click on the Dock icon.
    func personCame() {
        capture?.personCame()
        stoppedKeys?.personCame()
    }

    // A Quit's question shows on this window: from the menu or the Dock it comes with the focus, so that no typing notice
    // shows; another process's brings a hidden window in without it, and leaves a minimized one in the Dock (ADR-0091).
    func prepareForQuestion(activating: Bool) -> NSWindow {
        if activating {
            personCame()
            if machineWindow.isMiniaturized {
                machineWindow.deminiaturize(nil)
            }
            show(activating: true)
        } else if !machineWindow.isVisible, !machineWindow.isMiniaturized {
            show(activating: false)
        }
        return machineWindow
    }

    // The worker became active while the window waits for the person: true when it says how to type in it, as its
    // subtitle does.
    func becameActive() -> Bool {
        guard (capture?.state ?? stoppedKeys?.state)?.dropsKeys == true else { return false }
        announce(MachineWindowWords.clickToType(machine: model.spec.name))
        return true
    }

    // MARK: - The machine's reports

    private func observeModel() {
        withObservationTracking {
            _ = model.report
            _ = model.traits
            _ = model.isStarting
            _ = model.macOSWait
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.observeModel()
                self?.modelChanged()
            }
        }
    }

    private func modelChanged() {
        let report = model.report
        updateSubtitle()
        capture?.machineChanged(takesInput: model.commands.takesInput)
        capture?.pasteIsTheMacs = report.clipboard?.sharing.carriesToGuest ?? false
        capture?.capturesPointer = model.traits.capturesPointer
        container?.offersCapturePointer = model.traits.capturesPointer
        capture?.style = model.shortcuts
        if let clipboard = report.clipboard {
            clipboardItem?.show(clipboard)
            DockPresence.badge(for: clipboard)
        }
        if let sound = report.sound {
            soundItem?.show(sound, changes: model.traits.changesSound)
        }
        if let display = report.display, display != shownDisplay {
            shownDisplay = display
            container?.displaySize = (display.width, display.height)
            if container != nil {
                perform(sizing.shows(display, content: contentSize, screen: screenSize))
            }
        }
        toolbarDelegate.update(commands: model.commands)
        followPage()
        followControl(container == nil ? nil : report.control)
        machineWindow.toolbar?.validateVisibleItems()
    }

    // The Clipboard and Sound items, which their menus' owners make.
    private func toolbarItem(_ identifier: NSToolbarItem.Identifier) -> NSToolbarItem? {
        switch identifier {
        case ClipboardToolbarItem.identifier:
            let item = ClipboardToolbarItem { [weak self] sharing in self?.choose(sharing) }
            if let status = model.report.clipboard {
                item.show(status)
            }
            clipboardItem = item
            return item
        case SoundToolbarItem.identifier:
            let item = SoundToolbarItem(
                mute: { [weak self] muted in self?.setMuted(muted) },
                microphone: { [weak self] on in self?.setMicrophone(on) })
            item.show(model.report.sound, changes: model.traits.changesSound)
            soundItem = item
            return item
        default:
            return nil
        }
    }

    // MARK: - An agent's lease (ADR-0077)

    // The window keeps its display's size as the accessory comes, changes and goes, and a lease shows a window the
    // person closed without taking the focus.
    private func followControl(_ control: ControlState?) {
        guard let control else {
            if let accessory = controlAccessory,
                let index = machineWindow.titlebarAccessoryViewControllers.firstIndex(
                    of: accessory)
            {
                keepingContentSize { machineWindow.removeTitlebarAccessoryViewController(at: index) }
            }
            controlAccessory = nil
            followAgent(nil)
            return
        }
        if let accessory = controlAccessory {
            // Its sentence may take another number of lines.
            if accessory.state != control {
                keepingContentSize { accessory.show(control) }
            }
        } else {
            let accessory = ControlAccessory(target: self)
            accessory.show(control)
            controlAccessory = accessory
            keepingContentSize { machineWindow.addTitlebarAccessoryViewController(accessory) }
            if showsForLease, !machineWindow.isVisible {
                show(activating: false)
            }
        }
        followAgent(control)
    }

    // While an agent drives the running machine nothing of the person's reaches the guest and their touch takes the
    // machine; the runner reports the pause only once the agent's keys and buttons are up, so the person's input never
    // meets the agent's (ADR-0085).
    private func followAgent(_ control: ControlState?) {
        let drives = control != nil && container != nil && model.commands.agentDrives
        if let capture, drives != capture.isWatching {
            if drives {
                capture.watchAgent()
            } else {
                capture.stopWatchingAgent()
            }
            if let control, machineWindow.isVisible, !machineWindow.isMiniaturized {
                if drives {
                    announce(MachineWindowWords.watching(control, machine: model.spec.name))
                } else if control.isPaused {
                    announce(MachineWindowWords.control(control))
                }
            }
            applySystemShortcuts()
            applyPresentation()
            updateSubtitle()
        }
        followAgentPointer()
    }

    // Only over a window on screen, as the paused overlay.
    private func followAgentPointer() {
        guard let agentPointer else { return }
        guard let control = model.report.control, let container, model.commands.agentDrives,
            machineWindow.isVisible, !machineWindow.isMiniaturized
        else {
            agentPointer.hide()
            return
        }
        agentPointer.show(
            holder: control.lease.holder.name, over: displayArea,
            display: (container.displaySize.width, container.displaySize.height))
    }

    // Full screen keeps its frame: the display letterboxes there.
    private func keepingContentSize(_ change: () -> Void) {
        guard !machineWindow.styleMask.contains(.fullScreen), let content = machineWindow.contentView else {
            change()
            return
        }
        let before = content.frame.height
        let shown = contentSize
        change()
        machineWindow.layoutIfNeeded()
        let kept = WindowFrames.keepingContent(
            of: machineWindow.frame, from: before, to: content.frame.height, within: machineWindow.screen?.visibleFrame)
        // The frame below gives the content its size from before, which asks the display for nothing.
        sizing.keepsContent(shown)
        machineWindow.setFrame(kept, display: true)
    }

    // The agent stops here at once, before osmatesd hears of it.
    @objc func takeControl(_ sender: Any?) {
        let model = model
        Task { await model.takeControl() }
    }

    @objc func resumeAgent(_ sender: Any?) {
        run(failure: String(localized: "The agent was not resumed")) { try await $0.resumeAgent() }
    }

    @objc func endAgentSession(_ sender: Any?) {
        run(failure: String(localized: "The agent's session did not end")) { try await $0.endAgentSession() }
    }

    @objc func undoAgentSession(_ sender: Any?) {
        Task { [weak self] in
            guard let self, let way = try? await model.sessionUndo(), machineWindow.attachedSheet == nil else { return }
            do {
                try await model.undoAgentSession(from: way) { await self.confirmUndo($0) }
            } catch {
                present(model.recoverable(title: String(localized: "The agent's session was not undone"), error))
            }
        }
    }

    // The person chose it, so the alert has no destructive style; it has no default button either, so that Return
    // does not undo by habit.
    private func confirmUndo(_ way: MachineWindowModel.SessionUndo) async -> Bool {
        guard machineWindow.attachedSheet == nil else { return false }
        let snapshot = way.snapshot
        let holder = model.report.control?.holder ?? snapshot.session?.clientName ?? String(localized: "the agent")
        let alert = NSAlert()
        alert.messageText = String(localized: "Undo \(holder)’s session on \(model.spec.name)?")
        alert.informativeText = [
            String(
                localized:
                    "\(model.spec.name)’s disks return to \(snapshot.createdAt.formatted(date: .omitted, time: .shortened)). Changes since then are lost, yours included. It’s turned off without shutting down, and writes to shared folders it hadn’t finished are lost too. Copies on this Mac stay as they are."
            ),
            way.savedFirst.map(MachineText.savedFirst),
        ].compactMap(\.self).joined(separator: " ")
        let undo = alert.addButton(withTitle: String(localized: "Undo Session"))
        undo.keyEquivalent = ""
        alert.addButton(withTitle: String(localized: "Cancel")).keyEquivalent = "\u{1b}"
        show(activating: true)
        return await withCheckedContinuation { continuation in
            alert.beginSheetModal(for: machineWindow) { response in
                continuation.resume(returning: response == .alertFirstButtonReturn)
            }
        }
    }

    // In the title bar, so it shows in full screen too while the machine holds the keyboard.
    private func updateSubtitle() {
        machineWindow.subtitle = MachineWindowWords.subtitle(
            model.report, showsNetwork: model.networkNotice != nil,
            capture: (capture?.state ?? stoppedKeys?.state)?.cue,
            releasesWithChord: !NSWorkspace.shared.isVoiceOverEnabled, transfer: dropStatus)
    }

    private func announce(_ text: String) {
        NSAccessibility.post(
            element: machineWindow, notification: .announcementRequested,
            userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    // MARK: - The state page (ADR-0048)

    // A paused machine's page takes the display's place and the focus, which goes back to the display with the
    // resume; a stopped machine's is the window's content.
    private func followPage() {
        guard isStopped || model.report.state == .paused,
            let content = MachineStatePage.Content(
                model.report, traits: model.traits, machine: model.spec.name, isStarting: model.isStarting,
                wait: model.macOSWait)
        else { return hidePage() }
        let shown = MachineStatePage(content) { [weak self] action in self?.perform(action) }
        if let page {
            page.rootView = shown
            return
        }
        let page = MachineStatePage.hostingView(shown)
        self.page = page
        if let container {
            displayTakesFocusBack = machineWindow.firstResponder === container.displayView
            _ = machineWindow.makeFirstResponder(nil)
            container.page = page
        } else {
            machineWindow.contentView = page
        }
    }

    private func hidePage() {
        guard let container, page != nil else { return }
        container.page = nil
        page = nil
        if displayTakesFocusBack {
            _ = machineWindow.makeFirstResponder(container.displayView)
        }
        displayTakesFocusBack = false
    }

    private func perform(_ action: MachineAction) {
        switch action {
        case .start: start()
        // A suspended machine resumes through Start, from its saved memory (ADR-0064).
        case .resume: isStopped ? start() : resume()
        case .cancelStart: cancelStart()
        default: break
        }
    }

    // The display's part of the screen, where the agent's pointer goes.
    private var displayArea: NSRect {
        guard let container else { return machineWindow.frame }
        return machineWindow.convertToScreen(container.convert(container.displayView.frame, to: nil))
    }

    // MARK: - Capture

    // The subtitle says how to release while the keyboard is held, and VoiceOver hears it at the first capture and
    // after the person's release (ADR-0048).
    private func captureChanged(_ change: CaptureState.Change) {
        let policy = applySystemShortcuts()
        switch change {
        case .captured(let announces), .pointerHeld(let announces):
            if announces, let cue = capture?.state.cue {
                announce(
                    MachineWindowWords.announcement(
                        cue, releasesWithChord: !NSWorkspace.shared.isVoiceOverEnabled,
                        staysWithMac: policy.staysWithMac))
            }
        case .released, .pointerReleased, .none:
            break
        }
        captureCueChanged()
        applyPresentation()
    }

    private func captureCueChanged() {
        updateSubtitle()
        toolbarDelegate.update(
            captureHelp: MachineWindowWords.captureHelp(
                releasesWithChord: !NSWorkspace.shared.isVoiceOverEnabled,
                staysWithMac: systemShortcuts.policy.staysWithMac))
    }

    // An agent that drives leaves the keyboard the Mac's (ADR-0085).
    private var isEffectivelyCaptured: Bool {
        (capture?.state.isCaptured ?? false) && capture?.isWatching != true
    }

    // MARK: - System shortcuts (ADR-0054)

    // While an agent drives, the Mac's shortcuts stay the Mac's: the person's keys reach no guest (ADR-0085).
    @discardableResult
    private func applySystemShortcuts() -> SystemShortcutPolicy {
        let policy = systemShortcuts.windowChanged(
            isCaptured: isEffectivelyCaptured, isFullScreen: machineWindow.styleMask.contains(.fullScreen))
        input.capturesSystemKeys(policy.capturesSystemKeys)
        container?.systemShortcutsGoToGuest = policy.systemShortcutsGoToGuest
        return policy
    }

    private static let askedForTrust = "AskedForAccessibility"

    // The trust reaches the process that runs the engine's devices, so the person reads what it gives before macOS
    // asks; macOS asks once, and later picks name the place to turn it on.
    @objc func allowSystemShortcuts(_ sender: Any?) {
        switch SystemShortcutPolicy.allowStep(hasAsked: UserDefaults.standard.bool(forKey: Self.askedForTrust)) {
        case .explain:
            let alert = NSAlert()
            alert.messageText = String(localized: "Let OSMates control this Mac’s interface?")
            alert.informativeText = String(
                localized: """
                    macOS lists this under Device Control and Data Access. OSMates then turns off the Mac’s \
                    shortcuts, such as ⌘Space and Mission Control, while a machine’s window holds the keyboard. Any \
                    app allowed here can press buttons and type in other apps. Machines on OSMates’ own engine run \
                    their devices inside OSMates, so a guest that broke out of them would get the same control.
                    """)
            alert.addButton(withTitle: String(localized: "Continue"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            alert.beginSheetModal(for: machineWindow) { [weak self] response in
                guard response == .alertFirstButtonReturn else { return }
                UserDefaults.standard.set(true, forKey: Self.askedForTrust)
                self?.systemShortcuts.askForTrust()
            }
        case .openSettings:
            alert(
                String(localized: "Turn on OSMates in System Settings"),
                String(
                    localized:
                        "Open System Settings > Privacy & Security > Device Control and Data Access, turn on OSMates, then click the machine’s window."
                ))
        }
    }

    private func applyPresentation() {
        guard machineWindow.styleMask.contains(.fullScreen) else { return }
        let options = Self.options(fullScreen(isCaptured: isEffectivelyCaptured))
        if NSApp.presentationOptions != options {
            NSApp.presentationOptions = options
        }
    }

    private func fullScreen(isCaptured: Bool) -> FullScreenPresentation {
        FullScreenPresentation(
            isFullScreen: true, isCaptured: isCaptured, takesCommandTab: !systemShortcuts.policy.viewCapturesSystemKeys)
    }

    private static func options(_ presentation: FullScreenPresentation) -> NSApplication.PresentationOptions {
        var options: NSApplication.PresentationOptions = presentation.isFullScreen ? [.fullScreen] : []
        switch presentation.menuBar {
        case .shown: break
        case .autoHidden: options.insert(.autoHideMenuBar)
        case .hidden: options.insert(.hideMenuBar)
        }
        switch presentation.dock {
        case .shown: break
        case .autoHidden: options.insert(.autoHideDock)
        case .hidden: options.insert(.hideDock)
        }
        if presentation.disablesProcessSwitching {
            options.insert(.disableProcessSwitching)
        }
        return options
    }

    // MARK: - Size (ADR-0044, ADR-0048)

    private var contentSize: DisplayWindowSizing.Size {
        let size = machineWindow.contentRect(forFrameRect: machineWindow.frame).size
        return DisplayWindowSizing.Size(width: size.width, height: size.height)
    }

    private var screenSize: DisplayWindowSizing.Size? {
        guard let visible = (machineWindow.screen ?? NSScreen.main)?.visibleFrame else { return nil }
        let size = machineWindow.contentRect(forFrameRect: visible).size
        return DisplayWindowSizing.Size(width: size.width, height: size.height)
    }

    private func perform(_ actions: [DisplayWindowSizing.Action]) {
        for action in actions {
            switch action {
            case .request(let display):
                Task {
                    guard case .failed? = await model.windowAsks(for: display)?.outcome, container != nil else {
                        return
                    }
                    perform(sizing.requestFailed(content: contentSize, screen: screenSize))
                }
            case .resizeWindow(let size):
                resize(to: NSSize(width: size.width, height: size.height))
            }
        }
        constrain()
    }

    // Full screen keeps its size: the display letterboxes there. The top left corner stays.
    private func resize(to content: NSSize) {
        guard !machineWindow.styleMask.contains(.fullScreen) else { return }
        var frame = machineWindow.frameRect(forContentRect: NSRect(origin: .zero, size: content))
        frame.origin = NSPoint(x: machineWindow.frame.minX, y: machineWindow.frame.maxY - frame.height)
        if let visible = machineWindow.screen?.visibleFrame {
            frame.origin.x = min(max(frame.origin.x, visible.minX), max(visible.minX, visible.maxX - frame.width))
            frame.origin.y = min(max(frame.origin.y, visible.minY), max(visible.minY, visible.maxY - frame.height))
        }
        machineWindow.setFrame(frame, display: true)
    }

    private func constrain() {
        let minimum = sizing.minimumContentSize
        let increments = sizing.resizeIncrements
        machineWindow.contentMinSize = NSSize(width: minimum.width, height: minimum.height)
        machineWindow.contentResizeIncrements = NSSize(width: increments.width, height: increments.height)
    }

    func windowWillStartLiveResize(_ notification: Notification) {
        sizing.liveResizeStarted()
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        guard container != nil else { return }
        perform(sizing.liveResizeEnded(content: contentSize))
    }

    func windowDidResize(_ notification: Notification) {
        followAgentPointer()
        guard container != nil, let deadline = sizing.contentChanged(to: contentSize, at: .now) else { return }
        settleTimer?.invalidate()
        settleTimer = Timer.scheduledTimer(withTimeInterval: Self.seconds(deadline - .now), repeats: false) {
            [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.container != nil else { return }
                self.perform(self.sizing.settle(at: max(deadline, .now)))
            }
        }
    }

    func windowDidMove(_ notification: Notification) {
        followAgentPointer()
    }

    func windowDidMiniaturize(_ notification: Notification) {
        followAgentPointer()
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        followAgentPointer()
    }

    func windowDidChangeBackingProperties(_ notification: Notification) {
        guard container != nil else { return }
        perform(sizing.screenScaleChanged(to: Int(machineWindow.backingScaleFactor), content: contentSize))
    }

    // MARK: - Full screen

    // The toolbar stays for the session with View > Always Show Toolbar in Full Screen, so the title and the subtitle
    // that says how to release show while the menu bar is hidden; otherwise it goes for the session. Either way the
    // content keeps its size whether the menu bar shows or not, so a capture never resizes the guest.
    func windowWillEnterFullScreen(_ notification: Notification) {
        toolbarShownBeforeFullScreen = machineWindow.toolbar?.isVisible
        // Saved, a hide outlived a worker that ended in full screen.
        machineWindow.toolbar?.autosavesConfiguration = false
        machineWindow.toolbar?.isVisible = FullScreenToolbarPreference().isOn
    }

    @objc func toggleToolbarInFullScreen(_ sender: Any?) {
        let preference = FullScreenToolbarPreference()
        preference.isOn.toggle()
        if machineWindow.styleMask.contains(.fullScreen) {
            machineWindow.toolbar?.isVisible = preference.isOn
        }
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        applySystemShortcuts()
        applyPresentation()
        followAgentPointer()
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        let windowed = Self.options(FullScreenPresentation(isFullScreen: false, isCaptured: false))
        if NSApp.presentationOptions != windowed {
            NSApp.presentationOptions = windowed
        }
        restoreToolbar()
        applySystemShortcuts()
        followAgentPointer()
    }

    func windowDidFailToEnterFullScreen(_ window: NSWindow) {
        restoreToolbar()
    }

    private func restoreToolbar() {
        if let shown = toolbarShownBeforeFullScreen {
            machineWindow.toolbar?.isVisible = shown
        }
        toolbarShownBeforeFullScreen = nil
        machineWindow.toolbar?.autosavesConfiguration = true
    }

    func window(
        _ window: NSWindow, willUseFullScreenPresentationOptions proposedOptions: NSApplication.PresentationOptions = []
    ) -> NSApplication.PresentationOptions {
        Self.options(fullScreen(isCaptured: isEffectivelyCaptured))
    }

    // MARK: - Key window

    func windowDidBecomeKey(_ notification: Notification) {
        capture?.windowKeyChanged(true)
        Task { await model.windowBecameKey() }
    }

    func windowDidResignKey(_ notification: Notification) {
        capture?.windowKeyChanged(false)
        Task { await model.windowResignedKey() }
    }

    // A running machine's window only hides; a stopped one's ends its worker.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard !isStopped else {
            NSApp.terminate(nil)
            return false
        }
        sender.orderOut(nil)
        followAgentPointer()
        let model = model
        Task { await model.windowClosed() }
        return false
    }

    // MARK: - Commands

    @objc func primaryAction(_ sender: Any?) {
        switch model.commands.primary {
        case .start: start()
        case .pause: pause()
        case .resume: resume()
        }
    }

    @objc func startMachine(_ sender: Any?) {
        start()
    }

    // Start's Option alternate: once without the virtio GPU (ADR-0114).
    @objc func startMachineOnBasicDisplay(_ sender: Any?) {
        start(basicDisplay: true)
    }

    // Machine > Pause or Resume, beside Start; the toolbar and the Dock menu have one item for the three.
    @objc func pauseOrResume(_ sender: Any?) {
        switch model.commands.primary {
        case .pause: pause()
        case .resume: resume()
        case .start: break
        }
    }

    // Machine > Suspend and the Dock menu's: the window stays, and Resume starts the machine again (ADR-0064).
    @objc func suspendMachine(_ sender: Any?) {
        run(failure: String(localized: "\(model.spec.name) could not be suspended")) {
            try await $0.suspend()
        }
    }

    @objc func shutDownMachine(_ sender: Any?) {
        run(failure: String(localized: "\(model.spec.name) could not shut down")) {
            try await $0.shutDown()
        }
    }

    // osmatesd stops the machine and starts it again with its window; this worker ends with the stop (ADR-0086).
    @objc func restartMachine(_ sender: Any?) {
        run(failure: String(localized: "\(model.spec.name) could not restart")) {
            try await $0.restart()
        }
    }

    // A run on the direct path asks before an allowlist takes its network off (ADR-0086 decision 6).
    @objc func chooseNetworkAccess(_ sender: NSMenuItem) {
        guard let mode = (sender.representedObject as? String).flatMap(EgressMode.init(rawValue:)),
            mode != model.egress?.policy.mode
        else { return }
        let model = model
        let failure = String(localized: "\(model.spec.name)’s network access did not change")
        guard model.asksBeforeLimiting(to: mode), machineWindow.attachedSheet == nil else {
            run(failure: failure) { _ = try await $0.setEgress(.mode(mode)) }
            return
        }
        RestartQuestion.ask(machine: model.spec.name, on: machineWindow) { [weak self] answer in
            switch answer {
            case .restart:
                self?.run(failure: failure) {
                    _ = try await $0.setEgress(.mode(mode))
                    try await $0.restart()
                }
            case .later:
                self?.run(failure: failure) { _ = try await $0.setEgress(.mode(mode)) }
            case .cancel:
                break
            }
        }
    }

    @objc func editAllowedDestinations(_ sender: Any?) {
        openLink(AppLink(machine: model.spec.id, destination: .settings(pane: .network)))
    }

    @objc func showNetworkActivity(_ sender: Any?) {
        NetworkActivityWindow.show(for: model)
    }

    // An uncommon action that loses the guest's unsaved work, so it asks first: Return does not confirm it, and Escape
    // cancels it.
    @objc func forceStopMachine(_ sender: Any?) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Force \(model.spec.name) to stop?")
        alert.informativeText = MachineText.forceStopWarning(StopPolicy.forceStopWarning(model.report))
        let force = alert.addButton(withTitle: String(localized: "Force Stop"))
        force.hasDestructiveAction = true
        force.keyEquivalent = ""
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.beginSheetModal(for: machineWindow) { [weak self] response in
            guard response == .alertFirstButtonReturn, let model = self?.model else { return }
            Task { await model.forceStop() }
        }
    }

    @objc func takeSnapshot(_ sender: Any?) {
        guard model.commands.canTakeSnapshot, machineWindow.attachedSheet == nil else { return }
        let model = model
        let sheet = SnapshotSheet(machine: model.spec.name, isPaused: model.isPausedByPerson) { name, includingMemory in
            _ = try await model.takeSnapshot(named: name, includingMemory: includingMemory)
        }
        snapshotSheet = sheet
        show(activating: true)
        sheet.begin(on: machineWindow) { [weak self] error in
            self?.snapshotSheet = nil
            if let error {
                self?.present(
                    model.recoverable(
                        title: String(localized: "The snapshot of \(model.spec.name) was not taken"), error))
            }
        }
    }

    // An Open panel as a sheet, which takes the keyboard from the guest as the snapshot sheet does; a link or an alias
    // is refused before anything is sent (ADR-0152).
    @objc func insertDisc(_ sender: Any?) {
        guard model.commands.canChangeDisc, !model.isChangingDisc, machineWindow.attachedSheet == nil else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        panel.allowedContentTypes = Self.discTypes
        panel.message = MachineText.discPanelMessage(machine: model.spec.name)
        panel.prompt = model.disc == nil ? String(localized: "Insert") : String(localized: "Change")
        show(activating: true)
        panel.beginSheetModal(for: machineWindow) { [weak self] response in
            guard response == .OK, let file = panel.url, let self else { return }
            self.run(failure: String(localized: "The disc did not go in \(self.model.spec.name)")) {
                try await $0.insertDisc(file)
            }
        }
    }

    @objc func ejectDisc(_ sender: Any?) {
        run(failure: String(localized: "The disc did not come out of \(model.spec.name)")) { try await $0.ejectDisc() }
    }

    static let discTypes = [UTType(filenameExtension: "iso") ?? .diskImage, UTType(filenameExtension: "cdr")]
        .compactMap(\.self)

    // The app's windows for the machine, opened by link; a link never changes the machine (ADR-0079).
    @objc func showSnapshots(_ sender: Any?) {
        openLink(AppLink(machine: model.spec.id, destination: .snapshots))
    }

    @objc func showMachineSettings(_ sender: Any?) {
        openLink(AppLink(machine: model.spec.id, destination: .settings(pane: nil)))
    }

    // The app's Agents window for the machine (ADR-0107 point 1).
    @objc func showAgentActivity(_ sender: Any?) {
        openLink(AppLink(machine: model.spec.id, destination: .activity))
    }

    @objc func showRecordings(_ sender: Any?) {
        openLink(AppLink(machine: model.spec.id, destination: .recordings))
    }

    // Takes the machine from an agent that drives it first, as the person's keys do (ADR-0085).
    @objc func sendKeys(_ sender: NSMenuItem) {
        guard let keys = sender.representedObject as? SendKeys else { return }
        run(failure: String(localized: "The keys did not reach \(model.spec.name)")) { model in
            await model.personUsedWindow()
            try await model.send(keys)
        }
    }

    // Machine > Keyboard Shortcuts and the Keys toolbar menu, as `osmates vm set --shortcuts` (ADR-0054).
    @objc func chooseShortcuts(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let profile = ShortcutProfile(rawValue: raw) else {
            return
        }
        run(failure: String(localized: "The keyboard shortcuts did not change")) { try await $0.setShortcuts(profile) }
    }

    @objc func chooseClipboard(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let sharing = ClipboardSharing(rawValue: raw) else {
            return
        }
        choose(sharing)
    }

    func choose(_ sharing: ClipboardSharing) {
        run(failure: String(localized: "The clipboard setting did not change")) { try await $0.setClipboard(sharing) }
    }

    @objc func toggleMute(_ sender: NSMenuItem) {
        setMuted(!(model.report.sound?.settings.muted ?? true))
    }

    @objc func toggleMicrophone(_ sender: NSMenuItem) {
        setMicrophone(!(model.report.sound?.settings.microphone ?? false))
    }

    func setMuted(_ muted: Bool) {
        run(failure: String(localized: "The sound did not change")) { try await $0.setMuted(muted) }
    }

    func setMicrophone(_ on: Bool) {
        run(failure: String(localized: "The microphone did not change")) { try await $0.setMicrophone(on) }
    }

    @objc func toggleKeyboardCapture(_ sender: Any?) {
        guard let capture else { return }
        if capture.state.isCaptured {
            capture.release()
        } else {
            capture.capture()
        }
    }

    // While an agent drives, the person takes control first, as a click does; the hold starts once watching ends
    // (ADR-0085, ADR-0113).
    @objc func togglePointerCapture(_ sender: Any?) {
        guard let capture else { return }
        if capture.state.holdsPointer {
            capture.releasePointer()
            return
        }
        if capture.isWatching {
            let model = model
            Task { await model.takeControl() }
        }
        capture.capturePointer()
    }

    // Inside the person's paste, the one read of the pasteboard macOS allows without asking (ADR-0045).
    @objc func paste(_ sender: Any?) {
        let read = pasteboard.readForPaste()
        let model = model
        Task {
            await model.personUsedWindow()
            await model.paste(await read.pasted())
        }
    }

    private func pause() {
        run(failure: String(localized: "\(model.spec.name) could not pause")) { try await $0.pause() }
    }

    private func resume() {
        run(failure: String(localized: "\(model.spec.name) could not resume")) { try await $0.resume() }
    }

    private func run(failure message: String, _ body: @escaping (MachineWindowModel) async throws -> Void) {
        let model = model
        Task {
            do {
                try await body(model)
            } catch {
                present(model.recoverable(title: message, error))
            }
        }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        validate(menuItem.action, menuItem: menuItem)
    }

    func validateToolbarItem(_ item: NSToolbarItem) -> Bool {
        validate(item.action, menuItem: nil)
    }

    private func validate(_ action: Selector?, menuItem: NSMenuItem?) -> Bool {
        let commands = model.commands
        switch action {
        case #selector(primaryAction(_:)):
            menuItem?.title = MachineText.primary(commands.primary)
            return commands.canDoPrimary && !model.isStarting
        case #selector(startMachine(_:)):
            return commands.primary == .start && commands.canDoPrimary && !model.isStarting
        case #selector(startMachineOnBasicDisplay(_:)):
            return commands.primary == .start && commands.canDoPrimary && !model.isStarting
                && model.report.state != .suspended && model.traits.canStartWithBasicDisplay
        case #selector(pauseOrResume(_:)):
            menuItem?.title = MachineText.primary(commands.primary == .resume ? .resume : .pause)
            return commands.primary != .start && commands.canDoPrimary
        case #selector(suspendMachine(_:)):
            return commands.canSuspend
        case #selector(shutDownMachine(_:)):
            return commands.canShutDown
        case #selector(forceStopMachine(_:)):
            return commands.canForceStop
        case #selector(restartMachine(_:)):
            return commands.canRestart
        case #selector(chooseNetworkAccess(_:)):
            let mode = model.egress?.policy.mode ?? model.spec.egressPolicy.mode
            menuItem?.state = mode.rawValue == menuItem?.representedObject as? String ? .on : .off
            return model.hasLibraryWindows || model.report.state == .running || model.report.state == .paused
        case #selector(editAllowedDestinations(_:)):
            return model.hasLibraryWindows
        case #selector(showNetworkActivity(_:)):
            return true
        case #selector(takeSnapshot(_:)):
            return commands.canTakeSnapshot && machineWindow.attachedSheet == nil
        case #selector(insertDisc(_:)):
            menuItem?.title = MachineText.insertDisc(changing: model.disc != nil)
            return commands.canChangeDisc && !model.isChangingDisc && machineWindow.attachedSheet == nil
        case #selector(ejectDisc(_:)):
            menuItem?.title = MachineText.eject(model.disc.map(DiscFile.name(of:)))
            return commands.canChangeDisc && model.disc != nil && !model.isChangingDisc
        case #selector(showSnapshots(_:)), #selector(showMachineSettings(_:)), #selector(showAgentActivity(_:)),
            #selector(showRecordings(_:)):
            return model.hasLibraryWindows
        case #selector(sendKeys(_:)):
            return commands.canSendKeys
        case #selector(chooseShortcuts(_:)):
            menuItem?.state = model.shortcuts?.rawValue == menuItem?.representedObject as? String ? .on : .off
            return model.report.state == .running || model.report.state == .paused
        case #selector(toggleToolbarInFullScreen(_:)):
            menuItem?.state = FullScreenToolbarPreference().isOn ? .on : .off
            return true
        case #selector(allowSystemShortcuts(_:)):
            let offersAllow = systemShortcuts.offersAllow
            if let menuItem, let menu = menuItem.menu {
                menuItem.isHidden = !offersAllow
                let index = menu.index(of: menuItem)
                if index > 0, menu.items[index - 1].isSeparatorItem {
                    menu.items[index - 1].isHidden = !offersAllow
                }
            }
            return offersAllow
        case #selector(chooseClipboard(_:)):
            menuItem?.state =
                model.report.clipboard?.sharing.rawValue == menuItem?.representedObject as? String ? .on : .off
            return model.report.state == .running || model.report.state == .paused
        case #selector(toggleKeyboardCapture(_:)):
            let state = capture?.state ?? CaptureState()
            menuItem?.title = MachineText.captureItem(state.menuItem)
            return container != nil && (state.isCaptured || state.canCapture)
        case #selector(togglePointerCapture(_:)):
            let state = capture?.state ?? CaptureState()
            menuItem?.title = MachineText.captureItem(state.pointerMenuItem)
            return container != nil && model.traits.capturesPointer && (state.holdsPointer || state.machineTakesInput)
        case #selector(paste(_:)):
            return model.report.clipboard.map { $0.sharing.carriesToGuest && $0.channel.isReady } ?? false
        case #selector(toggleMute(_:)), #selector(toggleMicrophone(_:)):
            return model.report.sound != nil && model.traits.changesSound
        case #selector(takeControl(_:)):
            return commands.canTakeControl
        case #selector(resumeAgent(_:)):
            return commands.canResumeAgent
        case #selector(endAgentSession(_:)):
            return commands.canEndAgentSession
        case #selector(undoAgentSession(_:)):
            return model.report.control?.canUndo ?? false
        default:
            return true
        }
    }

    // Machine > Clipboard follows the channel, and Machine > Sound the sound, as the toolbar's menus do.
    func menuNeedsUpdate(_ menu: NSMenu) {
        let built: NSMenu
        if menu.identifier == SoundToolbarItem.menuIdentifier {
            built = SoundToolbarItem.menu(
                for: model.report.sound, changes: model.traits.changesSound, target: self,
                mute: #selector(toggleMute(_:)), microphone: #selector(toggleMicrophone(_:)))
        } else {
            guard let status = model.report.clipboard else { return }
            built = ClipboardToolbarItem.menu(for: status, target: self, action: #selector(chooseClipboard(_:)))
        }
        menu.removeAllItems()
        for item in built.items {
            built.removeItem(item)
            menu.addItem(item)
        }
    }

    // MARK: - The Dock menu

    func dockMenu() -> NSMenu {
        let menu = NSMenu()
        let primary = NSMenuItem(
            title: MachineText.primary(model.commands.primary), action: #selector(primaryAction(_:)), keyEquivalent: "")
        let suspend = NSMenuItem(
            title: String(localized: "Suspend"), action: #selector(suspendMachine(_:)), keyEquivalent: "")
        let shutDown = NSMenuItem(
            title: String(localized: "Shut Down"), action: #selector(shutDownMachine(_:)), keyEquivalent: "")
        let snapshot = NSMenuItem(
            title: String(localized: "Take Snapshot…"), action: #selector(takeSnapshot(_:)), keyEquivalent: "")
        for item in [primary, suspend, shutDown, snapshot] {
            item.target = self
            menu.addItem(item)
        }
        return menu
    }

    // MARK: - Stopped

    // The display and its view go, so that the machine they belong to can go too; the page takes the window.
    func showStopped() {
        if let capture {
            capture.end()
            stoppedKeys = StoppedWindowKeys(window: machineWindow, state: capture.state)
        }
        capture = nil
        agentPointer?.hide()
        if machineWindow.styleMask.contains(.fullScreen) {
            machineWindow.toggleFullScreen(nil)
        }
        container?.page = nil
        page = nil
        container = nil
        displayTakesFocusBack = false
        isStopped = true
        machineWindow.initialFirstResponder = nil
        // Until the report says how it stopped, which the page then shows.
        machineWindow.contentView = NSView()
        followPage()
        _ = machineWindow.makeFirstResponder(nil)
        machineWindow.saveFrame(usingName: "OSMates machine \(model.spec.id)")
        modelChanged()
    }

    // Start, or a failure's action: a start once without its network (ADR-0078), one that waits in line, or one from
    // the disk (ADR-0104). A wait that Cancel Start ended says nothing.
    private func start(_ action: RecoveryAction? = nil, basicDisplay: Bool = false) {
        guard isStopped, !model.isStarting else { return }
        machineWindow.saveFrame(usingName: "OSMates machine \(model.spec.id)")
        let model = model
        let forThePerson = stoppedKeys?.state.isAttended == true
        Task {
            do {
                let worker =
                    if let action {
                        try await model.perform(action, forThePerson: forThePerson)
                    } else {
                        try await model.start(forThePerson: forThePerson, basicDisplay: basicDisplay)
                    }
                if let worker { handOver(worker) }
            } catch is CancellationError {
            } catch {
                present(model.recoverable(title: String(localized: "\(model.spec.name) did not start"), error))
            }
        }
    }

    private func cancelStart() {
        run(failure: String(localized: "The start of \(model.spec.name) was not cancelled")) {
            try await $0.cancelStart()
        }
    }

    // A start from the disk asks first, with no default button: it discards the saved memory.
    private func confirm(_ action: RecoveryAction) {
        // Eject Anyway and Change Anyway throw nothing away, and work on a running machine too (ADR-0152).
        if case .changeDiscAnyway(_, let change) = action {
            return run(failure: String(localized: "The disc of \(model.spec.name) did not change")) {
                try await $0.changeDisc(change)
            }
        }
        guard action.isDestructive else { return start(action) }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Start “\(model.spec.name)” from its disk?")
        alert.informativeText = String(
            localized: "Its saved memory is discarded, with what was open in it. You can’t undo this.")
        let button = alert.addButton(withTitle: String(localized: "Start From Disk"))
        button.hasDestructiveAction = true
        button.keyEquivalent = ""
        alert.addButton(withTitle: String(localized: "Cancel")).keyEquivalent = "\u{1b}"
        show(alert) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            self?.start(action)
        }
    }

    // MARK: - Drops and alerts (ADR-0043)

    // Under the title, while files dropped on the window or dragged off it copy, and after a drop nothing took.
    func showDrop(_ text: String?) {
        dropStatus = text
        updateSubtitle()
    }

    func alert(_ message: String, _ information: String) {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = information
        show(alert)
    }

    // OK first and the default, then the window's actions, never the default; not NSAlert(error:), whose first option
    // is the default and has no destructive style (ADR-0104).
    func present(_ failure: RecoverableFailure) {
        let alert = NSAlert()
        alert.messageText = failure.title
        alert.informativeText = failure.recoverySuggestion ?? ""
        alert.addButton(withTitle: String(localized: "OK"))
        for action in failure.actions {
            let button = alert.addButton(withTitle: RecoveryText.title(of: action))
            button.keyEquivalent = ""
            button.hasDestructiveAction = action.isDestructive
        }
        show(alert) { [weak self] response in
            let index = response.rawValue - NSApplication.ModalResponse.alertSecondButtonReturn.rawValue
            guard failure.actions.indices.contains(index) else { return }
            self?.confirm(failure.actions[index])
        }
    }

    // A sheet when the window shows and has none, else on its own.
    private func show(_ alert: NSAlert, then respond: @escaping (NSApplication.ModalResponse) -> Void = { _ in }) {
        if machineWindow.isVisible, machineWindow.attachedSheet == nil {
            alert.beginSheetModal(for: machineWindow, completionHandler: respond)
        } else {
            respond(alert.runModal())
        }
    }

    private static func seconds(_ duration: Duration) -> TimeInterval {
        let (seconds, attoseconds) = duration.components
        return max(0, Double(seconds) + Double(attoseconds) / 1e18)
    }
}
