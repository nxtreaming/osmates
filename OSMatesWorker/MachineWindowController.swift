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
    NSToolbarItemValidation, NSMenuDelegate, MachineWindowActions, MachineMenuActions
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
    // The display's size as the window asks for it, following the Mac's displays and the visible size a Debug worker's
    // TestScreenSize gives the window (ADR-0170).
    private let sizer: DisplayWindowSizer
    // Paused, or stopped with the window kept: the state page in the display's place (ADR-0048).
    private var page: NSHostingView<MachineStatePage>?
    private var displayTakesFocusBack = false
    private var isStopped = false
    private let toolbarDelegate: MachineToolbar
    // The toolbars of the machine's further displays' windows, whose items act through this window (ADR-0188).
    private var furtherToolbars: [(delegate: MachineToolbar, toolbar: NSToolbar)] = []
    // The windows of the machine's other displays, which share its capture, and the agent's pointer over each
    // (ADR-0226).
    private var displayWindows: [Int: (controller: WeakDisplayWindow, pointer: AgentPointerOverlay)] = [:]
    // Whether one of the machine's windows is key, which the clipboard follows (ADR-0045).
    private var machineIsKey = false
    private var clipboardItems: [ClipboardToolbarItem] = []
    private var soundItems: [SoundToolbarItem] = []
    private var cameraItems: [CameraToolbarItem] = []
    private var voiceOver: NSKeyValueObservation?
    private var toolbarShownBeforeFullScreen: Bool?
    private var dropStatus: String?
    private var shownDisplay: DisplaySpec?
    private var snapshotSheet: SnapshotSheet?
    // While an agent drives the machine (ADR-0077 point 12), and its pointer over the display (ADR-0085).
    private var controlAccessory: ControlAccessory?
    private var viewedAccessory: ViewedAccessory?
    // While a macOS guest can use less than half of the machine's memory (ADR-0177).
    private var memoryAccessory: MemoryAccessory?
    var agentPointer: AgentPointerOverlay? {
        didSet { followAgentPointer() }
    }
    // False for a machine started without its window, which a lease leaves closed (ADR-0071 point 13).
    var showsForLease = true
    // Once its Start has the machine running in a new worker, the window goes and hands the person over to it.
    var handOver: (_ worker: Int32) -> Void = { _ in }
    // Opens a link in the app the worker belongs to (ADR-0079, ADR-0155).
    var openLink: (AppLink) -> Void = { _ in }
    // Opens Settings > Account in that app (ADR-0164 point 18).
    var openAccountSettings: () -> Void = {}
    // View > Enter Full Screen on All Displays, which the worker runs over every window of the machine (ADR-0226).
    weak var allDisplays: AllDisplaysController?
    private let offersAllDisplays: Bool
    // View > Show Apps Only, which the worker runs for a Windows machine on the engine (ADR-0249 point 2).
    weak var appsOnly: AppsOnlyController?
    private let offersAppsOnly: Bool

    // Unattended, the window opened without the person's request: the display area has the focus, not the display, and
    // keys go nowhere until the person comes to it (ADR-0074).
    init(
        model: MachineWindowModel, showing view: NSView, input: any DisplayInput, pasteboard: SystemPasteboard,
        systemShortcuts: SystemShortcuts, attended: Bool, screens: any HostScreenChanges,
        feignedScreen: @escaping () -> DisplayWindowSizing.Size? = { nil },
        feignedPointScale: @escaping () -> Int? = { nil }, offersAllDisplays: Bool = false,
        offersAppsOnly: Bool = false
    ) {
        self.model = model
        self.offersAllDisplays = offersAllDisplays
        self.offersAppsOnly = offersAppsOnly
        self.pasteboard = pasteboard
        self.input = input
        self.systemShortcuts = systemShortcuts
        let spec = model.spec
        let display = spec.display ?? DisplaySpec(width: 1024, height: 768)
        let window = MachineWindow(
            contentRect: .zero, styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered,
            defer: false)
        machineWindow = window
        sizer = DisplayWindowSizer(
            window: window,
            sizing: DisplayWindowSizing(
                display: display, engine: spec.boot.engine, system: spec.guestSystem,
                screenScale: Int((window.screen ?? NSScreen.main)?.backingScaleFactor ?? 1)),
            screens: screens, feignedScreen: feignedScreen, feignedPointScale: feignedPointScale,
            ask: { [model] in await model.windowAsks(for: $0) })
        let traits = model.traits
        toolbarDelegate = MachineToolbar(
            trailing: (traits.hasClipboard ? [ClipboardToolbarItem.identifier] : [])
                + (traits.hasSound ? [SoundToolbarItem.identifier] : [])
                + (traits.hasCamera ? [CameraToolbarItem.identifier] : []),
            offersAllDisplays: offersAllDisplays, offersAppsOnly: offersAppsOnly,
            keysMenu: { MainMenu.sendKeysMenu(traits: traits, withStyles: true) })
        super.init(window: window)
        window.title = model.name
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
            displaying: view, focusing: input.focusView, width: display.width, height: display.height,
            machineName: model.name)
        self.container = container
        window.contentView = container
        let frameName = "OSMates machine \(spec.id)"
        let fits = !window.setFrameUsingName(frameName)
        // Naming the frame sets it to the saved one again, so it comes before the window takes its display's size.
        window.setFrameAutosaveName(frameName)
        sizer.open(fittingFirst: fits, keepingSavedSize: false)
        sizer.showsDisplay = { [weak self] in self?.container != nil }
        sizer.screensSettled = { [weak self] in self?.followAgentPointer() }

        let capture = InputCapture(
            window: window, container: container, input: input, style: model.shortcuts,
            system: model.traits.system, attended: attended)
        window.initialFirstResponder = capture.state.opensWithDisplayFocus ? container.focusView : container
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
    // The apps-only view ends first, as the question is the machine's.
    func prepareForQuestion(activating: Bool) -> NSWindow {
        appsOnly?.leave()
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
        announce(MachineWindowWords.clickToType(machine: model.name))
        return true
    }

    // MARK: - The machine's reports

    private func observeModel() {
        withObservationTracking {
            _ = model.commands
            _ = model.clipboard
            _ = model.sound
            _ = model.camera
            _ = model.startWait
            _ = model.report
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.observeModel()
                self?.modelChanged()
            }
        }
    }

    private func modelChanged() {
        let report = model.report
        followName()
        updateSubtitle()
        capture?.machineChanged(takesInput: model.commands.takesInput)
        capture?.pasteIsTheMacs = model.clipboard?.takesMacPaste ?? false
        capture?.capturesPointer = model.traits.capturesPointer
        container?.offersCapturePointer = model.traits.capturesPointer
        capture?.style = model.shortcuts
        for item in clipboardItems {
            item.show(
                model.clipboard, canChoose: model.commands.actions.canChooseClipboard,
                isAgentSandbox: model.traits.isAgentSandbox)
        }
        for item in soundItems {
            item.show(model.sound, changes: model.traits.changesSound)
        }
        for item in cameraItems {
            item.show(model.camera)
        }
        snapshotSheet?.model.condition = model.condition
        if let display = report.display, display != shownDisplay {
            shownDisplay = display
            container?.displaySize = (display.width, display.height)
            if container != nil {
                sizer.shows(display)
            }
        }
        let machineScale = report.display?.scale ?? model.spec.display?.scale ?? 1
        for entry in displayWindows.values {
            entry.controller.value?.machineChanged(report, machineScale: machineScale)
        }
        toolbarDelegate.update(commands: model.commands)
        for further in furtherToolbars {
            further.delegate.update(commands: model.commands)
            further.toolbar.validateVisibleItems()
        }
        followPage()
        followControl(container == nil ? nil : report.control)
        followViewers(report.viewers)
        followMemory(report.state.isFinal ? nil : report.memoryShortfall)
        machineWindow.toolbar?.validateVisibleItems()
    }

    // On the stopped page too: a view outlives the window's display.
    private func followViewers(_ viewers: [String]) {
        guard !viewers.isEmpty else {
            if let accessory = viewedAccessory,
                let index = machineWindow.titlebarAccessoryViewControllers.firstIndex(of: accessory)
            {
                keepingContentSize { machineWindow.removeTitlebarAccessoryViewController(at: index) }
            }
            viewedAccessory = nil
            return
        }
        if let accessory = viewedAccessory {
            if accessory.viewers != viewers {
                keepingContentSize { accessory.show(viewers) }
            }
        } else {
            let accessory = ViewedAccessory()
            accessory.show(viewers)
            viewedAccessory = accessory
            keepingContentSize { machineWindow.addTitlebarAccessoryViewController(accessory) }
        }
    }

    private func followMemory(_ shortfall: MacOSMemoryShortfall?) {
        guard let shortfall else {
            if let accessory = memoryAccessory,
                let index = machineWindow.titlebarAccessoryViewControllers.firstIndex(of: accessory)
            {
                keepingContentSize { machineWindow.removeTitlebarAccessoryViewController(at: index) }
            }
            memoryAccessory = nil
            return
        }
        if let accessory = memoryAccessory {
            if accessory.shortfall != shortfall {
                keepingContentSize { accessory.show(shortfall) }
            }
        } else {
            let accessory = MemoryAccessory(target: self)
            accessory.show(shortfall)
            memoryAccessory = accessory
            keepingContentSize { machineWindow.addTitlebarAccessoryViewController(accessory) }
        }
    }

    // The Clipboard and Sound items, which their menus' owners make.
    private func toolbarItem(_ identifier: NSToolbarItem.Identifier) -> NSToolbarItem? {
        switch identifier {
        case ClipboardToolbarItem.identifier:
            let item = ClipboardToolbarItem(target: self)
            item.show(
                model.clipboard, canChoose: model.commands.actions.canChooseClipboard,
                isAgentSandbox: model.traits.isAgentSandbox)
            clipboardItems.append(item)
            return item
        case SoundToolbarItem.identifier:
            let item = SoundToolbarItem(target: self)
            item.show(model.sound, changes: model.traits.changesSound)
            soundItems.append(item)
            return item
        case CameraToolbarItem.identifier:
            let item = CameraToolbarItem(target: self)
            item.show(model.camera)
            cameraItems.append(item)
            return item
        default:
            return nil
        }
    }

    // Another window's toolbar of this machine's, as a further display's window has: the same items under the same
    // identifier, so customizing either changes both, acting through this window (ADR-0188).
    func makeToolbar() -> NSToolbar {
        let traits = model.traits
        let delegate = MachineToolbar(
            trailing: (traits.hasClipboard ? [ClipboardToolbarItem.identifier] : [])
                + (traits.hasSound ? [SoundToolbarItem.identifier] : [])
                + (traits.hasCamera ? [CameraToolbarItem.identifier] : []),
            offersAllDisplays: offersAllDisplays, offersAppsOnly: offersAppsOnly,
            keysMenu: { MainMenu.sendKeysMenu(traits: traits, withStyles: true) })
        delegate.target = self
        delegate.makeItem = { [weak self] identifier in self?.toolbarItem(identifier) }
        let toolbar = NSToolbar(identifier: traits.toolbarIdentifier)
        toolbar.delegate = delegate
        toolbar.allowsUserCustomization = true
        toolbar.autosavesConfiguration = true
        toolbar.displayMode = .iconOnly
        delegate.update(commands: model.commands)
        delegate.update(
            captureHelp: MachineWindowWords.captureHelp(
                releasesWithChord: !NSWorkspace.shared.isVoiceOverEnabled,
                staysWithMac: systemShortcuts.policy.staysWithMac))
        furtherToolbars.append((delegate, toolbar))
        return toolbar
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
                    announce(MachineWindowWords.watching(control, machine: model.name))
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

    // Only over a window on screen, as the paused overlay; each display's window has its own.
    private func followAgentPointer() {
        followDisplayPointers()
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

    private func followDisplayPointers() {
        let control = container == nil || !model.commands.agentDrives ? nil : model.report.control
        for (_, entry) in displayWindows {
            guard let display = entry.controller.value, let window = display.window, let control,
                window.isVisible, !window.isMiniaturized
            else {
                entry.pointer.hide()
                continue
            }
            let container = display.container
            entry.pointer.show(
                holder: control.lease.holder.name,
                over: window.convertToScreen(container.convert(container.displayView.frame, to: nil)),
                display: (container.displaySize.width, container.displaySize.height))
        }
    }

    // MARK: - The machine's other displays (ADR-0226)

    // A display's window joins the machine's capture, and gets an agent's pointer of its own.
    func adopt(_ display: DisplayWindowController, input: any DisplayInput) -> AgentPointerOverlay {
        let pointer = AgentPointerOverlay(parent: display.displayWindow)
        displayWindows[display.index] = (WeakDisplayWindow(display), pointer)
        capture?.add(window: display.displayWindow, container: display.container, input: input)
        followDisplayPointers()
        return pointer
    }

    func displayWindowKeyChanged(_ isKey: Bool) {
        machineKeyChanged(isKey)
    }

    // The key window in full screen sets the app's presentation; out of every full screen, the windowed one.
    func displayWindowFullScreenChanged() {
        applySystemShortcuts()
        if keyMachineWindow?.styleMask.contains(.fullScreen) == true {
            applyPresentation()
        } else if !machineWindows.contains(where: { $0.styleMask.contains(.fullScreen) }) {
            let windowed = Self.options(FullScreenPresentation(isFullScreen: false, isCaptured: false))
            if NSApp.presentationOptions != windowed {
                NSApp.presentationOptions = windowed
            }
        }
    }

    func displayWindowMoved(_ display: DisplayWindowController) {
        followDisplayPointers()
    }

    var fullScreenOptions: NSApplication.PresentationOptions {
        Self.options(fullScreen(isCaptured: isEffectivelyCaptured))
    }

    // Whether another of the machine's windows is key than `window`, so that a click there reaches the guest too.
    func anotherWindowIsKey(than window: NSWindow?) -> Bool {
        capture?.anotherWindowIsKey(than: window) ?? false
    }

    // Each of the machine's displays as its window shows it, for a drag that leaves one.
    var hitTargets: [DisplayHitTest.Target] {
        var targets: [DisplayHitTest.Target] = []
        if let container, machineWindow.isVisible, !machineWindow.isMiniaturized {
            targets.append(
                DisplayHitTest.Target(
                    display: 0, frame: displayArea, width: container.displaySize.width,
                    height: container.displaySize.height))
        }
        targets += displayWindows.values.compactMap { $0.controller.value?.hitTarget }
        return targets
    }

    private var machineWindows: [NSWindow] {
        [machineWindow] + displayWindows.values.compactMap { $0.controller.value?.window }
    }

    private var keyMachineWindow: NSWindow? {
        machineWindows.first { $0.isKeyWindow }
    }

    // Display 0's, for Full Screen on All Displays.
    var displaySizer: DisplayWindowSizer {
        sizer
    }

    // MARK: - Full Screen on All Displays (ADR-0226)

    @objc func toggleFullScreenOnAllDisplays(_ sender: Any?) {
        allDisplays?.choose()
    }

    // MARK: - Apps only (ADR-0249 point 2)

    @objc func toggleAppsOnly(_ sender: Any?) {
        appsOnly?.toggle()
    }

    var isInFullScreen: Bool {
        machineWindows.contains { $0.styleMask.contains(.fullScreen) }
    }

    // Full Screen on All Displays ends as its command does; the window alone leaves as its own command does.
    func leaveFullScreenForAppsOnly() {
        if allDisplays?.state.isOn == true {
            allDisplays?.choose()
        } else if machineWindow.styleMask.contains(.fullScreen) {
            machineWindow.toggleFullScreen(nil)
        }
    }

    // The window hides while the apps show in windows of their own; it still runs the machine's menus and toolbar.
    func hideForAppsOnly() {
        machineWindow.orderOut(nil)
        followAgentPointer()
    }

    // The display follows the window again, at its size.
    func releaseDisplayAfterAppsOnly() {
        sizer.resume(showing: shownDisplay)
    }

    // The setting takes effect after a log out, which the alert says; the button opens Desktop & Dock.
    func explainSeparateSpaces() {
        let alert = NSAlert()
        alert.messageText = MachineWindowWords.separateSpacesTitle
        alert.informativeText = MachineWindowWords.separateSpacesMessage
        alert.addButton(withTitle: MachineWindowWords.openDesktopAndDockSettings)
        alert.addButton(withTitle: String(localized: "Cancel")).keyEquivalent = "\u{1b}"
        let respond: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .alertFirstButtonReturn else { return }
            Self.openDesktopAndDockSettings()
        }
        let window = keyMachineWindow ?? machineWindow
        if window.isVisible, window.attachedSheet == nil {
            alert.beginSheetModal(for: window, completionHandler: respond)
        } else {
            respond(alert.runModal())
        }
    }

    private static func openDesktopAndDockSettings() {
        if let pane = URL(string: "x-apple.systempreferences:com.apple.Desktop-Settings.extension"),
            NSWorkspace.shared.open(pane)
        {
            return
        }
        NSWorkspace.shared.open(URL(filePath: "/System/Applications/System Settings.app"))
    }

    // A key that moves between the machine's windows resigns one before the other becomes key, so a resign is judged
    // once both happened.
    private func machineKeyChanged(_ isKey: Bool) {
        capture?.windowKeyChanged(isKey)
        guard isKey else {
            DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.followMachineKey() } }
            return
        }
        followMachineKey()
    }

    // An app window of the apps-only view counts as the machine's window for the clipboard (ADR-0249 point 11); one
    // moving to another resigns first too.
    func appWindowsKeyChanged() {
        DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.followMachineKey() } }
    }

    private func followMachineKey() {
        let isKey = keyMachineWindow != nil || appsOnly?.hasKeyWindow == true
        applyPresentation()
        guard isKey != machineIsKey else { return }
        machineIsKey = isKey
        let model = model
        Task { isKey ? await model.windowBecameKey() : await model.windowResignedKey() }
    }

    // Full screen keeps its frame: the display letterboxes there.
    private func keepingContentSize(_ change: () -> Void) {
        guard !machineWindow.styleMask.contains(.fullScreen), let content = machineWindow.contentView else {
            change()
            return
        }
        let before = content.frame.height
        let shown = sizer.contentSize
        change()
        machineWindow.layoutIfNeeded()
        let kept = WindowFrames.keepingContent(
            of: machineWindow.frame, from: before, to: content.frame.height, within: machineWindow.screen?.visibleFrame)
        // The frame below gives the content its size from before, which asks the display for nothing.
        sizer.keepsContent(shown)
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

    // The app's Snapshots view of the machine, where its revert is.
    @objc func showSnapshots(_ sender: Any?) {
        openLink(AppLink(machine: model.spec.id, destination: .snapshots))
    }

    @objc func endAgentSession(_ sender: Any?) {
        run(failure: String(localized: "The agent's session did not end")) { try await $0.endAgentSession() }
    }

    // A snapshot osmatesd cannot read, or one it no longer has, is said rather than dropped.
    @objc func undoAgentSession(_ sender: Any?) {
        let failure = String(localized: "The agent’s session was not undone")
        Task { [weak self] in
            guard let self else { return }
            do {
                guard let way = try await model.sessionUndo() else {
                    alert(
                        failure,
                        String(localized: "“\(model.name)” has no snapshot of an agent’s session to return to."))
                    return
                }
                try await model.undoAgentSession(from: way) { await self.confirmUndo($0) }
            } catch {
                present(model.recoverable(title: failure, error))
            }
        }
    }

    // The person chose it, so the alert has no destructive style; it has no default button either, so that Return
    // does not undo by habit. Another sheet already showing answers no.
    private func confirmUndo(_ way: MachineWindowModel.SessionUndo) async -> Bool {
        guard machineWindow.attachedSheet == nil else { return false }
        let snapshot = way.snapshot
        let state = model.report.state
        let words = ConfirmationWords.undoAgentSession(
            agent: snapshot.session?.clientName ?? model.report.control?.lease.holder.name
                ?? String(localized: "the agent"),
            machine: model.name, returnsTo: snapshot.createdAt,
            isRunning: state == .running || state == .paused || state == .stopping, savedFirst: way.savedFirst)
        let alert = NSAlert()
        alert.messageText = words.title
        alert.informativeText = words.message
        alert.addButton(withTitle: words.action).keyEquivalent = ""
        alert.addButton(withTitle: String(localized: "Cancel")).keyEquivalent = "\u{1b}"
        show(activating: true)
        return await withCheckedContinuation { continuation in
            alert.beginSheetModal(for: machineWindow) { response in
                continuation.resume(returning: response == .alertFirstButtonReturn)
            }
        }
    }

    // A rename while the machine runs retitles its windows at once, which the Window menu, Mission Control and the
    // Dock's menu follow (ADR-0235).
    private func followName() {
        guard machineWindow.title != model.name else { return }
        machineWindow.title = model.name
        container?.machineName = model.name
        for entry in displayWindows.values {
            entry.controller.value?.machineRenamed(model.name)
        }
        NetworkActivityWindow.retitle(for: model)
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
                model.report, traits: model.traits, machine: model.name, isStarting: model.isStarting,
                wait: model.startWait)
        else { return hidePage() }
        let shown = MachineStatePage(content) { [weak self] action in self?.perform(action) }
        if let page {
            page.rootView = shown
            return
        }
        let page = MachineStatePage.hostingView(shown)
        self.page = page
        if let container {
            displayTakesFocusBack = machineWindow.firstResponder === container.focusView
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
            _ = machineWindow.makeFirstResponder(container.focusView)
        }
        displayTakesFocusBack = false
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
        let help = MachineWindowWords.captureHelp(
            releasesWithChord: !NSWorkspace.shared.isVoiceOverEnabled, staysWithMac: systemShortcuts.policy.staysWithMac
        )
        for delegate in [toolbarDelegate] + furtherToolbars.map(\.delegate) {
            delegate.update(captureHelp: help)
        }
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
            isCaptured: isEffectivelyCaptured,
            isFullScreen: (keyMachineWindow ?? machineWindow).styleMask.contains(.fullScreen))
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
            // macOS 27 renamed the pane (ADR-0081, ADR-0221).
            alert.informativeText =
                switch MacAccessibilityPane(host: SystemHostFacts.macOS) {
                case .deviceControlAndDataAccess:
                    String(
                        localized: """
                            macOS lists this under Device Control and Data Access. OSMates then turns off the Mac’s \
                            shortcuts, such as ⌘Space and Mission Control, while a machine’s window holds the \
                            keyboard. Any app allowed here can press buttons and type in other apps. Machines on the \
                            OSMates engine run their devices inside OSMates, so a guest that broke out of them would \
                            get the same control.
                            """)
                case .accessibility:
                    String(
                        localized: """
                            macOS lists this under Accessibility. OSMates then turns off the Mac’s shortcuts, such as \
                            ⌘Space and Mission Control, while a machine’s window holds the keyboard. Any app allowed \
                            here can press buttons and type in other apps. Machines on the OSMates engine run their \
                            devices inside OSMates, so a guest that broke out of them would get the same control.
                            """)
                }
            alert.addButton(withTitle: String(localized: "Continue"))
            alert.addButton(withTitle: String(localized: "Cancel")).keyEquivalent = "\u{1b}"
            alert.beginSheetModal(for: machineWindow) { [weak self] response in
                guard response == .alertFirstButtonReturn else { return }
                UserDefaults.standard.set(true, forKey: Self.askedForTrust)
                self?.systemShortcuts.askForTrust()
            }
        case .openSettings:
            let steps =
                switch MacAccessibilityPane(host: SystemHostFacts.macOS) {
                case .deviceControlAndDataAccess:
                    String(
                        localized:
                            "Open System Settings > Privacy & Security > Device Control and Data Access, turn on OSMates, then click the machine’s window."
                    )
                case .accessibility:
                    String(
                        localized:
                            "Open System Settings > Privacy & Security > Accessibility, turn on OSMates, then click the machine’s window."
                    )
                }
            alert(String(localized: "Turn on OSMates in System Settings"), steps)
        }
    }

    // The machine's key window in full screen hides the menu bar and the Dock while captured, a display's window as the
    // machine's (ADR-0048, ADR-0226).
    private func applyPresentation() {
        guard (keyMachineWindow ?? machineWindow).styleMask.contains(.fullScreen) else { return }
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

    func windowWillStartLiveResize(_ notification: Notification) {
        sizer.liveResizeStarted()
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        sizer.liveResizeEnded()
    }

    func windowDidResize(_ notification: Notification) {
        followAgentPointer()
        sizer.contentChanged()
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
        sizer.backingChanged()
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
        sizer.fullScreenChanged()
        allDisplays?.windowEntered(0)
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        restoreToolbar()
        displayWindowFullScreenChanged()
        followAgentPointer()
        sizer.fullScreenChanged()
        allDisplays?.windowExited(0)
    }

    func windowDidFailToEnterFullScreen(_ window: NSWindow) {
        restoreToolbar()
        allDisplays?.windowFailedToEnter(0)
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
        machineKeyChanged(true)
    }

    func windowDidResignKey(_ notification: Notification) {
        machineKeyChanged(false)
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

    // The toolbar's one item: Start, Pause or Resume.
    @objc func primaryAction(_ sender: Any?) {
        perform(model.commands.actions.resolve(.primary))
    }

    // The Machine menu's items, the Dock menu's and I/O > Disc's, each with its action.
    @objc func performMachineAction(_ sender: NSMenuItem) {
        guard let action = MachineMenus.action(of: sender) else { return }
        perform(action)
    }

    @objc func shutDownMachine(_ sender: Any?) {
        perform(.shutDown)
    }

    @objc func forceStopMachine(_ sender: Any?) {
        perform(.forceStop)
    }

    @objc func restartMachine(_ sender: Any?) {
        perform(.restart)
    }

    @objc func takeSnapshot(_ sender: Any?) {
        perform(.takeSnapshot)
    }

    // The engine's rule, then what the window itself needs: a stopped window starts, and an action that asks first
    // waits for the sheet that shows.
    private func allows(_ action: MachineAction) -> Bool {
        // The window knows its own start waits in line, which its report does not say (ADR-0104).
        if action == .cancelStart { return model.startWait != nil }
        guard model.commands.actions.allows(action) else { return false }
        switch action {
        case .start, .startWithBasicDisplay, .startInRecovery: return isStopped
        // A suspended machine's window starts it once it stopped; a paused one's resumes it.
        case .resume: return model.report.state == .suspended ? isStopped : true
        case .forceStop, .takeSnapshot, .undoAgentSession, .insertDisc, .isolate:
            return machineWindow.attachedSheet == nil
        default: return true
        }
    }

    // What the window does of the engine's actions; the library's own, as Delete, are in none of its menus.
    private func perform(_ action: MachineAction) {
        guard allows(action) else { return }
        switch action {
        case .start: start()
        // Start's Option alternates: once without the virtio GPU (ADR-0114), or in macOS Recovery (ADR-0237).
        case .startWithBasicDisplay: start(basicDisplay: true)
        case .startInRecovery: start(inRecovery: true)
        // A suspended machine resumes through Start, from its saved memory (ADR-0064).
        case .resume: isStopped ? start() : resume()
        case .pause: pause()
        case .cancelStart: cancelStart()
        // The window stays, and Resume starts the machine again (ADR-0064).
        case .suspend:
            run(failure: String(localized: "\(model.name) could not be suspended")) { try await $0.suspend() }
        case .shutDown:
            run(failure: String(localized: "\(model.name) could not shut down")) { try await $0.shutDown() }
        // osmatesd stops the machine and starts it again with its window; this worker ends with the stop (ADR-0086).
        case .restart:
            run(failure: String(localized: "\(model.name) could not restart")) { try await $0.restart() }
        case .forceStop: confirmForceStop()
        case .isolate: askIsolate()
        case .takeControl: takeControl(nil)
        case .resumeAgent: resumeAgent(nil)
        case .endAgentSession: endAgentSession(nil)
        case .undoAgentSession: undoAgentSession(nil)
        case .takeSnapshot: showSnapshotSheet()
        case .insertDisc: chooseDisc()
        case .ejectDisc:
            run(failure: String(localized: "The disc did not come out of \(model.name)")) {
                try await $0.ejectDisc()
            }
        // The app's views of the machine, opened by link; a link never changes the machine (ADR-0079, ADR-0107).
        case .showSnapshots: openLink(AppLink(machine: model.spec.id, destination: .snapshots))
        case .openSettings: openLink(AppLink(machine: model.spec.id, destination: .settings(pane: nil)))
        case .showActivity: openLink(AppLink(machine: model.spec.id, destination: .activity))
        case .showRecordings: openLink(AppLink(machine: model.spec.id, destination: .recordings))
        case .showInLibrary: openLink(AppLink(machine: model.spec.id, destination: .library))
        case .askAgent: openLink(AppLink(machine: model.spec.id, destination: .agent))
        // A template never runs, so its window never offers what the library does with one (ADR-0161).
        case .showWindow, .openTerminal, .openVSCode, .compactDisk, .exportDisk, .stopCreating, .resumeCreation,
            .delete, .moveToVolume, .showInFinder, .rename, .makeTemplate, .removeTemplate, .newFromTemplate,
            .updateMacOS:
            break
        }
    }

    // A run on the direct path asks before an allowlist takes its network off, and never limits it without asking:
    // while another sheet shows, the choice waits (ADR-0086 decision 6).
    @objc func chooseNetworkAccess(_ sender: NSMenuItem) {
        guard let mode = (sender.representedObject as? String).flatMap(EgressMode.init(rawValue:)),
            mode != model.egressMode
        else { return }
        let model = model
        let failure = String(localized: "\(model.name)’s network access did not change")
        guard model.asksBeforeLimiting(to: mode) else {
            run(failure: failure) { _ = try await $0.setEgress(.mode(mode)) }
            return
        }
        guard machineWindow.attachedSheet == nil else { return NSSound.beep() }
        show(activating: true)
        RestartQuestion.ask(machine: model.name, on: machineWindow) { [weak self] answer in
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

    private func askIsolate() {
        let model = model
        show(activating: true)
        IsolateQuestion.ask(machine: model.name, mode: model.egressMode, on: machineWindow) { [weak self] network in
            guard let network else { return }
            self?.run(failure: String(localized: "\(model.name) could not be fully isolated")) {
                try await $0.isolate(network)
            }
        }
    }

    // An uncommon action that loses the guest's unsaved work, so it asks first: Return does not confirm it, and Escape
    // cancels it.
    private func confirmForceStop() {
        let words = ConfirmationWords.forceStop(
            machine: model.name, warning: StopPolicy.forceStopWarning(model.report))
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = words.title
        alert.informativeText = words.message
        let force = alert.addButton(withTitle: words.action)
        force.hasDestructiveAction = true
        force.keyEquivalent = ""
        alert.addButton(withTitle: String(localized: "Cancel")).keyEquivalent = "\u{1b}"
        alert.beginSheetModal(for: machineWindow) { [weak self] response in
            guard response == .alertFirstButtonReturn, let model = self?.model else { return }
            Task { await model.forceStop() }
        }
    }

    // The shared fields over the machine's state as it is now, which the sheet follows while it shows; Cancel lets it
    // go. A name another snapshot has waits for a new one, and a failure says why with what the person can do.
    private func showSnapshotSheet() {
        guard snapshotSheet == nil else { return }
        let model = model
        let sheet = SnapshotSheet(
            model: model.snapshotSheet(), machine: model.name, memorySize: model.spec.memorySize)
        snapshotSheet = sheet
        show(activating: true)
        sheet.begin(on: machineWindow) { [weak self] outcome in
            self?.snapshotSheet = nil
            if case .failed(let error) = outcome {
                self?.present(
                    model.recoverable(
                        title: String(localized: "The snapshot of \(model.name) was not taken"), error))
            }
        }
    }

    // An Open panel as a sheet, which takes the keyboard from the guest as the snapshot sheet does; a link or an alias
    // is refused before anything is sent (ADR-0152).
    private func chooseDisc() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        panel.allowedContentTypes = Self.discTypes
        panel.message = MachineText.discPanelMessage(machine: model.name)
        panel.prompt = model.disc == nil ? String(localized: "Insert") : String(localized: "Change")
        show(activating: true)
        panel.beginSheetModal(for: machineWindow) { [weak self] response in
            guard response == .OK, let file = panel.url, let self else { return }
            self.run(failure: String(localized: "The disc did not go in \(self.model.name)")) {
                try await $0.insertDisc(file)
            }
        }
    }

    static let discTypes = [UTType(filenameExtension: "iso") ?? .diskImage, UTType(filenameExtension: "cdr")]
        .compactMap(\.self)

    // Takes the machine from an agent that drives it first, as the person's keys do (ADR-0085).
    @objc func sendKeys(_ sender: NSMenuItem) {
        guard let keys = sender.representedObject as? SendKeys else { return }
        run(failure: String(localized: "The keys did not reach \(model.name)")) { model in
            await model.personUsedWindow()
            try await model.send(keys)
        }
    }

    // I/O > Keyboard Shortcuts and the Keys toolbar menu, as `osmates vm set --shortcuts` (ADR-0054).
    @objc func chooseShortcuts(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let profile = ShortcutProfile(rawValue: raw) else {
            return
        }
        run(failure: String(localized: "The keyboard shortcuts did not change")) { try await $0.setShortcuts(profile) }
    }

    @objc func chooseClipboard(_ sender: NSMenuItem) {
        guard let sharing = MachineMenus.clipboardChoice(of: sender), model.commands.actions.canChooseClipboard,
            sharing == .off || !model.traits.isAgentSandbox
        else { return }
        run(failure: String(localized: "The clipboard setting did not change")) { try await $0.setClipboard(sharing) }
    }

    @objc func toggleMute(_ sender: NSMenuItem) {
        let muted = !(model.sound?.settings.muted ?? true)
        run(failure: String(localized: "The sound did not change")) { try await $0.setMuted(muted) }
    }

    @objc func toggleMicrophone(_ sender: NSMenuItem) {
        let on = !(model.sound?.settings.microphone ?? false)
        run(failure: String(localized: "The microphone did not change")) { try await $0.setMicrophone(on) }
    }

    @objc func toggleCamera(_ sender: NSMenuItem) {
        let on = !(model.camera?.settings.on ?? false)
        run(failure: String(localized: "The camera did not change")) { try await $0.setCamera(on) }
    }

    // An attached device goes out; a device with isochronous endpoints asks first, as the USB pane does (ADR-0191).
    @objc func toggleUSBDevice(_ sender: NSMenuItem) {
        guard let registryID = MachineMenus.usbDevice(of: sender),
            let entry = model.usb?.devices.first(where: { $0.device.registryID == registryID })
        else { return }
        if entry.attached {
            run(failure: String(localized: "“\(entry.label)” was not detached")) { try await $0.detachUSB(entry) }
            return
        }
        let attach: () -> Void = { [weak self] in
            self?.run(failure: String(localized: "“\(entry.label)” was not attached")) { try await $0.attachUSB(entry) }
        }
        guard let warning = entry.warnings.first else {
            attach()
            return
        }
        let alert = NSAlert()
        alert.messageText = String(localized: "Attach “\(entry.label)” to “\(model.name)”?")
        alert.informativeText = warning.sentence
        alert.addButton(withTitle: String(localized: "Attach"))
        let cancel = alert.addButton(withTitle: String(localized: "Cancel"))
        cancel.keyEquivalent = "\u{1b}"
        alert.beginSheetModal(for: machineWindow) { response in
            guard response == .alertFirstButtonReturn else { return }
            attach()
        }
    }

    @objc func openUSBSettings(_ sender: NSMenuItem) {
        openLink(AppLink(machine: model.spec.id, destination: .settings(pane: .usb)))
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
        run(failure: String(localized: "\(model.name) could not pause")) { try await $0.pause() }
    }

    private func resume() {
        run(failure: String(localized: "\(model.name) could not resume")) { try await $0.resume() }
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
        if item.action == #selector(toggleFullScreenOnAllDisplays(_:)) {
            item.toolTip = allDisplays?.help ?? MachineWindowWords.enterFullScreenOnAllDisplaysHelp
            item.paletteLabel = allDisplays?.title ?? MachineWindowWords.enterFullScreenOnAllDisplays
        }
        if item.action == #selector(toggleAppsOnly(_:)) {
            item.toolTip = appsOnly?.help ?? MachineWindowWords.showAppsOnlyHelp
        }
        return validate(item.action, menuItem: nil)
    }

    private func validate(_ action: Selector?, menuItem: NSMenuItem?) -> Bool {
        let commands = model.commands
        switch action {
        case #selector(performMachineAction(_:)):
            guard let menuItem, let machineAction = MachineMenus.action(of: menuItem) else { return false }
            if machineAction == .insertDisc {
                menuItem.title = MachineText.insertDisc(changing: model.disc != nil)
            } else if machineAction == .ejectDisc {
                menuItem.title = MachineText.eject(model.disc.map(DiscFile.name(of:)))
            }
            return allows(machineAction)
        case #selector(primaryAction(_:)):
            return allows(commands.actions.resolve(.primary))
        case #selector(shutDownMachine(_:)):
            return allows(.shutDown)
        case #selector(forceStopMachine(_:)):
            return allows(.forceStop)
        case #selector(restartMachine(_:)):
            return allows(.restart)
        case #selector(takeSnapshot(_:)):
            return allows(.takeSnapshot)
        case #selector(chooseNetworkAccess(_:)):
            let chosen = (menuItem?.representedObject as? String).flatMap(EgressMode.init(rawValue:))
            menuItem?.state = chosen == model.egressMode ? .on : .off
            // A limited run on Virtualization.framework goes through the worker's relay (ADR-0086).
            if chosen == .allowlist, model.spec.boot.engine == .virtualization {
                menuItem?.toolTip = ConfirmationWords.relaySpeed(machine: model.name)
            }
            let changes = model.hasLibraryWindows || model.report.state == .running || model.report.state == .paused
            let asks = chosen.map(model.asksBeforeLimiting(to:)) ?? false
            // An agent sandbox's network is never open (ADR-0082 point 12).
            let refused = chosen == .open && model.traits.isAgentSandbox
            return changes && !refused && !(asks && machineWindow.attachedSheet != nil)
        case #selector(editAllowedDestinations(_:)):
            return commands.actions.allows(.openSettings)
        case #selector(showNetworkActivity(_:)):
            return true
        case #selector(sendKeys(_:)):
            return commands.canSendKeys
        case #selector(chooseShortcuts(_:)):
            menuItem?.state = model.shortcuts?.rawValue == menuItem?.representedObject as? String ? .on : .off
            return model.report.state == .running || model.report.state == .paused
        case #selector(toggleToolbarInFullScreen(_:)):
            menuItem?.state = FullScreenToolbarPreference().isOn ? .on : .off
            return true
        // Dimmed with its reason for a machine of one display or a Mac of one screen (ADR-0226).
        case #selector(toggleFullScreenOnAllDisplays(_:)):
            menuItem?.title = allDisplays?.title ?? MachineWindowWords.enterFullScreenOnAllDisplays
            menuItem?.toolTip = allDisplays?.help
            return container != nil && allDisplays?.isEnabled == true
        case #selector(toggleAppsOnly(_:)):
            menuItem?.title = appsOnly?.title ?? MachineWindowWords.showAppsOnly
            return container != nil && appsOnly?.isAvailable == true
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
        case #selector(takeControl(_:)):
            return allows(.takeControl)
        case #selector(resumeAgent(_:)):
            return allows(.resumeAgent)
        case #selector(endAgentSession(_:)):
            return allows(.endAgentSession)
        case #selector(undoAgentSession(_:)):
            return allows(.undoAgentSession)
        default:
            return true
        }
    }

    // Machine follows the engine, I/O > Clipboard the channel and I/O > Sound the sound, as the toolbar's menus do.
    func menuNeedsUpdate(_ menu: NSMenu) {
        switch menu.identifier {
        case MainMenu.machineMenu:
            MainMenu.fillMachineMenu(menu, from: model.commands, target: self)
        case MainMenu.clipboardMenu:
            MachineMenus.fillClipboard(
                menu, status: model.clipboard, canChoose: model.commands.actions.canChooseClipboard,
                isAgentSandbox: model.traits.isAgentSandbox, target: self)
        case MainMenu.soundMenu:
            MachineMenus.fillSound(menu, report: model.sound, changes: model.traits.changesSound, target: self)
        case MainMenu.cameraMenu:
            MachineMenus.fillCamera(menu, report: model.camera, target: self)
        case MainMenu.usbMenu:
            MachineMenus.fillUSB(menu, listing: model.usb, target: self)
        default:
            break
        }
    }

    // MARK: - The Dock menu

    // The engine's: Start, Pause or Resume as the toolbar says it, Suspend, Shut Down and Take Snapshot….
    func dockMenu() -> NSMenu {
        let menu = NSMenu()
        MachineMenus.fill(menu, from: model.commands.actions, placement: .dockMenu, target: self)
        if let appsOnly, appsOnly.isOn {
            menu.addItem(.separator())
            let apps = appsOnly.openAppItems
            if !apps.isEmpty {
                let submenu = NSMenu(title: MachineWindowWords.openApp)
                for app in apps {
                    let item = NSMenuItem(title: app.title, action: #selector(openGuestApp(_:)), keyEquivalent: "")
                    item.representedObject = app.app
                    item.target = self
                    submenu.addItem(item)
                }
                let open = NSMenuItem(title: MachineWindowWords.openApp, action: nil, keyEquivalent: "")
                open.submenu = submenu
                menu.addItem(open)
            }
            let item = NSMenuItem(
                title: MachineWindowWords.showDesktop, action: #selector(toggleAppsOnly(_:)), keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        return menu
    }

    // The Dock menu's Open App: the guest app opens, or its windows come to the front.
    @objc func openGuestApp(_ sender: NSMenuItem) {
        guard let app = sender.representedObject as? String else { return }
        appsOnly?.openApp(app)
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
    private func start(_ action: RecoveryAction? = nil, basicDisplay: Bool = false, inRecovery: Bool = false) {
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
                        try await model.start(
                            forThePerson: forThePerson, basicDisplay: basicDisplay, inRecovery: inRecovery)
                    }
                if let worker { handOver(worker) }
            } catch is CancellationError {
            } catch {
                present(model.recoverable(title: String(localized: "\(model.name) did not start"), error))
            }
        }
    }

    private func cancelStart() {
        run(failure: String(localized: "The start of \(model.name) was not cancelled")) {
            try await $0.cancelStart()
        }
    }

    // A page opens in the browser, Account Settings… in the app and Insert Disc… the Open panel; a start from the disk
    // asks first, with no default button: it discards the saved memory.
    private func confirm(_ action: RecoveryAction) {
        switch action {
        // Eject Anyway and Change Anyway throw nothing away, and work on a running machine too (ADR-0152).
        case .changeDiscAnyway(_, let change):
            return run(failure: String(localized: "The disc of \(model.name) did not change")) {
                try await $0.changeDisc(change)
            }
        case .goAheadWhileRunning(_, .snapshot(let name, let memory)):
            return run(failure: String(localized: "The snapshot of \(model.name) was not taken")) {
                _ = try await $0.takeSnapshot(named: name, includingMemory: memory, force: true)
            }
        case .compactDisk:
            return run(failure: String(localized: "The disk of \(model.name) was not compacted")) {
                try await $0.shutDownAndCompact()
            }
        case .insertDisc:
            return chooseDisc()
        case .openPage(let page):
            NSWorkspace.shared.open(page.url)
            return
        case .accountSettings:
            return openAccountSettings()
        default:
            break
        }
        guard case .startFromDisk(_, let inRecovery) = action else { return start(action) }
        let words = ConfirmationWords.startFromDisk(machine: model.name, inRecovery: inRecovery)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = words.title
        alert.informativeText = words.message
        let button = alert.addButton(withTitle: words.action)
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
            let button = alert.addButton(withTitle: action.title())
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
}

// The worker owns the display windows; the machine's window only reaches them.
struct WeakDisplayWindow {
    weak var value: DisplayWindowController?

    init(_ value: DisplayWindowController) {
        self.value = value
    }
}
