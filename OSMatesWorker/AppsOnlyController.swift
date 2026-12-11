import AppKit
import IOSurface
import OSMatesApplication
import OSMatesDomain
import OSMatesHypervisor
import OSMatesInterface
import OSMatesPlatform
import OSMatesPresentation
import OSMatesSeamlessWire
import Observation
import XPC

// View > Show Apps Only (ADR-0249): AppsOnlyState's effects on the machine window, the display's size, the agent's
// watch, the hosts of the app windows and their frames, the launchers' sessions and the guest's apps, the person's
// pointer, keys and pastes, and the desktop window.
@MainActor
final class AppsOnlyController {
    typealias Host = AppsOnlyState.Host
    typealias Effect = AppsOnlyState.Effect

    private(set) var state = AppsOnlyState()
    private let runner: VirtualMachineRunner
    private let model: MachineWindowModel
    private weak var machine: MachineWindowController?
    private let pointer: DisplayPointer
    private let keys: @Sendable (KeyTransition) -> Void
    private let build: String
    private let log: (String) -> Void
    private let frames: AppsOnlyFrames
    private let cursor: AppsOnlyCursor
    private let desktop: AppsOnlyDesktop
    private let launchers: AppsOnlyLaunchers
    private let catalog: (any LauncherCatalog)?
    private let pasteboard: SystemPasteboard
    private var sessions: [Host: any AppsOnlyHostSession] = [:]
    // The guest's apps from its last list, which the Dock menu's Open App offers.
    private(set) var apps: [GuestApp] = []
    private var appsLoop: Task<Void, Never>?
    // Kept while the worker runs, so that leaving and showing apps only again does not sync sooner.
    private var launcherSyncs = AppsOnlyApps.LauncherSyncs()
    // Whether an app window was key when the machine window last heard, for the clipboard.
    private var toldKey = false
    // The screen the view took, by its UUID.
    private var screen: String?
    // The guest's windows past the 64 the view shows, as the log last said.
    private var leftOut = 0
    private var watching: Task<Void, Never>?
    private var fullScreenWait: Task<Void, Never>?
    private var timer: Timer?
    private var effects: [Effect] = []
    private var isApplying = false
    private var waiters: [CheckedContinuation<SeamlessState, Never>] = []
    private var observers: [any NSObjectProtocol] = []
    private var workspaceObservers: [any NSObjectProtocol] = []
    // The menus and the toolbar follow whether it is on.
    var changed: () -> Void = {}
    #if DEBUG
        // The guest checks' channel, which reads the frames and drives the hosts as their own events do.
        private(set) var appsOnlyCheck: AppsOnlyCheck?
        // The watch's last outcome the channel noted, so that it notes each change once.
        private var watchNoted: String?
    #endif

    static let watchWait = Duration.seconds(10)
    static let retryAfterFailure = Duration.seconds(1)
    // The agent's apps/list parks as long as windows/watch does.
    static let appsWait = Duration.seconds(10)
    static let appsRetry = Duration.seconds(5)
    // A request through osmatesd gets the state once the view came on or was refused, or after this.
    static let settleWait = Duration.seconds(30)

    // `catalog`: osmatesd's launchers; without it, every app's windows stay in the worker.
    init(
        runner: VirtualMachineRunner, model: MachineWindowModel, machine: MachineWindowController,
        display: any HypervisorDisplayView, keys: @escaping @Sendable (KeyTransition) -> Void, build: String,
        catalog: (any LauncherCatalog)?, pasteboard: SystemPasteboard, log: @escaping (String) -> Void
    ) {
        self.runner = runner
        self.model = model
        self.machine = machine
        self.keys = keys
        self.build = build
        self.catalog = catalog
        self.pasteboard = pasteboard
        self.log = log
        launchers = AppsOnlyLaunchers(build: build, machine: model.spec.id, log: log)
        pointer = display.pointer()
        frames = AppsOnlyFrames(surfaces: display.surfaces())
        cursor = AppsOnlyCursor(shapes: pointer.cursorShapes)
        desktop = AppsOnlyDesktop(
            machineName: model.name, style: model.shortcuts, makeView: { display.companion() }, keys: keys)
        frames.send = { [weak self] host, message, surface in self?.sessions[host]?.send(message, surface: surface) }
        frames.shown = { [weak self] width, height in
            self?.run { $0.displayShown(width: width, height: height, at: .now) }
        }
        cursor.send = { [weak self] host, shape in self?.sessions[host]?.send(.cursor(shape)) }
        cursor.pixelsPerPoint = { [weak self] in Double(self?.state.layout?.scale ?? 1) }
        launchers.connected = { [weak self] session in self?.launcherConnected(session) }
        launchers.received = { [weak self] message, session in self?.received(message, from: session) }
        launchers.disconnected = { [weak self] session in self?.launcherDisconnected(session) }
        #if DEBUG
            appsOnlyCheck = AppsOnlyCheck(machine: model.spec.id, controller: self, log: log)
            frames.appsOnlyCheckFrame = { [weak self] frame, held in self?.appsOnlyCheck?.frame(frame, heldBy: held) }
        #endif
        observeModel()
    }

    var isOn: Bool {
        state.phase != .off
    }

    // Offered for a Windows machine on the engine; Show Desktop while it is on.
    var isAvailable: Bool {
        isOn || (AppLaunchers.takes(model.spec) && model.report.state == .running)
    }

    var title: String {
        isOn ? MachineWindowWords.showDesktop : MachineWindowWords.showAppsOnly
    }

    var help: String {
        isOn ? MachineWindowWords.showDesktopHelp : MachineWindowWords.showAppsOnlyHelp
    }

    // MARK: - Requests

    // View > Show Apps Only or Show Desktop, the toolbar item and the Dock menu; a refusal says why.
    func toggle() {
        let on = !isOn
        Task {
            let answer = await request(on)
            guard on, !answer.on, let reason = answer.reason else { return }
            machine?.alert(MachineText.appsOnlyRefused, reason)
        }
    }

    // osmatesd's setSeamless, and the person's: once on, or refused with the reason.
    func request(_ on: Bool, opening: String? = nil) async -> SeamlessState {
        #if DEBUG
            appsOnlyCheck?.note("asked \(on ? "on" : "off")\(opening.map { ", opening \($0)" } ?? "")")
        #endif
        if on {
            let starting = conditions(agentAnswers: await runner.desktopAgentAnswers)
            run { $0.start(starting, opening: opening, at: .now) }
        } else {
            run { $0.leave() }
        }
        guard state.phase == .starting else { return current }
        return await withCheckedContinuation { waiter in
            waiters.append(waiter)
            Task { [weak self] in
                try? await Task.sleep(for: Self.settleWait)
                self?.settleWaiters()
            }
        }
    }

    // The library's Show Window, and a question that shows on the machine window.
    func leave() {
        run { $0.leave() }
    }

    var current: SeamlessState {
        state.state(machine: model.name)
    }

    private func settleWaiters() {
        let waiting = waiters
        waiters = []
        for waiter in waiting {
            waiter.resume(returning: current)
        }
    }

    // The machine pauses, suspends or stops: the view ends, and the hosts' sessions with it. The reason goes to
    // osmatesd and the launchers, which word theirs in English.
    func machineEnded(_ machineState: VirtualMachineState) {
        let reason =
            switch machineState {
            case .paused: "\(model.name) is paused."
            case .suspended: "\(model.name) is suspended."
            default: "\(model.name) stopped."
            }
        run { $0.machineEnded(reason, showsMachineWindow: machineState == .paused) }
    }

    // The worker ends: everything the view made goes.
    func stop() {
        machineEnded(.stopped)
        watching?.cancel()
        fullScreenWait?.cancel()
        timer?.invalidate()
        frames.stop()
        cursor.stop()
        desktop.close()
        launchers.stop()
        appsLoop?.cancel()
        #if DEBUG
            appsOnlyCheck?.stop()
        #endif
        for observer in observers + workspaceObservers {
            NotificationCenter.default.removeObserver(observer)
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        observers = []
        workspaceObservers = []
        settleWaiters()
    }

    private func conditions(agentAnswers: Bool) -> AppsOnlyState.Conditions {
        let window = machine?.window
        let chosen = window?.isVisible == true ? window?.screen ?? NSScreen.main : NSScreen.main
        screen = chosen.flatMap(SystemHostScreens.uuid(of:))
        return AppsOnlyState.Conditions(
            offered: AppLaunchers.takes(model.spec), agentAnswers: agentAnswers,
            visibleFrame: Self.rect(chosen?.visibleFrame ?? .zero), scale: scale,
            isFullScreen: machine?.isInFullScreen ?? false, style: model.shortcuts)
    }

    private var scale: Int {
        model.report.display?.scale ?? model.spec.display?.scale ?? 1
    }

    // MARK: - The state and its effects

    // Effects apply in order: those of an event that comes while others apply wait for them.
    private func run(_ change: (inout AppsOnlyState) -> [Effect]) {
        effects += change(&state)
        guard !isApplying else { return }
        isApplying = true
        while !effects.isEmpty {
            apply(effects.removeFirst())
        }
        isApplying = false
        schedule()
        followKey()
    }

    private func schedule() {
        timer?.invalidate()
        timer = nil
        guard let deadline = state.nextDeadline else { return }
        let (seconds, attoseconds) = (deadline - .now).components
        let interval = max(0, Double(seconds) + Double(attoseconds) / 1e18) + 0.001
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.run { $0.tick(at: .now) } }
        }
    }

    private func apply(_ effect: Effect) {
        switch effect {
        case .leaveFullScreen: leaveFullScreen()
        case .holdDisplay: machine?.displaySizer.hold()
        case .releaseDisplay: machine?.releaseDisplayAfterAppsOnly()
        case .resizeDisplay(let width, let height, let scale): resize(width: width, height: height, scale: scale)
        case .startWatching: startWatching()
        case .stopWatching: stopWatching()
        case .hideMachineWindow: machine?.hideForAppsOnly()
        case .showMachineWindow: machine?.show(activating: NSApp.isActive)
        case .showDesktop(let frame): showDesktop(at: Self.rect(frame))
        case .hideDesktop: desktop.hide()
        case .windows(let host, let specs): session(for: host)?.send(.windows(specs.map(AppsOnlyWire.spec)))
        case .endHost(let host, let reason): end(host, reason: reason)
        case .openLauncher(let app): openLauncher(app)
        case .openApp(let app): open(app)
        case .arrange(let order): arrange(order)
        case .act(let window, let action): act(on: window, action)
        case .readMacOrder: readMacOrder()
        case .pointer(let input): send(input)
        case .keys(let transitions):
            #if DEBUG
                appsOnlyCheck?.inputHanded(down: transitions.contains(where: \.isDown))
            #endif
            transitions.forEach(keys)
        case .keySteps(let host, let serial, let menus): sessions[host]?.send(.keySteps(serial: serial, menus: menus))
        case .beep(let host): sessions[host]?.send(.beep)
        case .activate(let host):
            if host == .worker {
                NSApp.activate()
            } else {
                sessions[host]?.send(.activate)
            }
        case .yield(let host, let target):
            guard let process = process(of: target) else { break }
            if host == .worker {
                _ = NSRunningApplication(processIdentifier: process)?.activate(from: .current, options: [])
            } else {
                sessions[host]?.send(.yield(to: process))
            }
        case .attention(let host): sessions[host]?.send(.attention)
        case .frames(let on): frames.run(on)
        case .personUsed: personUsed()
        case .settled: settled()
        }
    }

    private func process(of host: Host) -> Int32? {
        let process = host == .worker ? ProcessInfo.processInfo.processIdentifier : sessions[host]?.process
        return process.flatMap { $0 > 0 ? $0 : nil }
    }

    private func settled() {
        if isOn {
            cursor.start()
            followSystem()
            startApps()
        } else {
            cursor.stop()
            frames.stop()
            desktop.hide()
            launchers.stop()
            appsLoop?.cancel()
            appsLoop = nil
            apps = []
            workspaceObservers.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
            workspaceObservers = []
        }
        settleWaiters()
        changed()
    }

    // MARK: - The machine window and the display (ADR-0249 points 2 and 3)

    // Once its windows left full screen, or AppKit did not answer in time.
    private func leaveFullScreen() {
        machine?.leaveFullScreenForAppsOnly()
        fullScreenWait?.cancel()
        fullScreenWait = Task { [weak self] in
            let deadline = ContinuousClock.now + AllDisplaysController.transitionTime
            while !Task.isCancelled, ContinuousClock.now < deadline, self?.machine?.isInFullScreen == true {
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard !Task.isCancelled else { return }
            self?.run { $0.fullScreenLeft(at: .now) }
        }
    }

    private func resize(width: Int, height: Int, scale: Int) {
        let model = model
        let log = log
        Task {
            let result = await model.windowAsks(for: DisplaySpec(width: width, height: height, scale: scale))
            if case .failed(let reason)? = result?.outcome {
                log("The display did not take \(width) x \(height) for the app windows: \(reason)")
            }
        }
    }

    // The screen the view took changes, or goes: the main screen's visible frame then.
    private func screensChanged() {
        let chosen = NSScreen.screens.first { SystemHostScreens.uuid(of: $0) == screen } ?? NSScreen.main
        guard let chosen else { return }
        screen = SystemHostScreens.uuid(of: chosen)
        run { $0.screenChanged(visibleFrame: Self.rect(chosen.visibleFrame), scale: scale, at: .now) }
    }

    private func observeModel() {
        withObservationTracking {
            _ = model.report
            _ = model.shortcuts
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.observeModel()
                self?.modelChanged()
            }
        }
    }

    private func modelChanged() {
        state.styleChanged(model.shortcuts)
        desktop.style = model.shortcuts
        let machineState = model.report.state
        if isOn, machineState != .running {
            machineEnded(machineState)
        }
        changed()
    }

    private func followSystem() {
        guard observers.isEmpty else { return }
        observers.append(
            NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.screensChanged() }
            })
        observers.append(
            NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification, object: NSApp, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.desktop.comeForward() }
            })
        guard workspaceObservers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        for name in [
            NSWorkspace.didActivateApplicationNotification, NSWorkspace.didHideApplicationNotification,
            NSWorkspace.didUnhideApplicationNotification,
        ] {
            workspaceObservers.append(
                center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.readMacOrder() }
                })
        }
    }

    // MARK: - The desktop window (ADR-0249 point 14)

    // Over the app windows and key while the worker is the active app, or a launcher, which hands the activation to the
    // worker; while another app is, right above the app windows, never over that app's, with one bounce of the Dock
    // tile.
    private func showDesktop(at frame: NSRect) {
        guard !desktop.isShown else { return desktop.move(to: frame) }
        let active = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let worker = ProcessInfo.processInfo.processIdentifier
        if NSApp.isActive || active == worker {
            return desktop.show(at: frame, .front)
        }
        if let active, let launcher = sessions.first(where: { $0.key != .worker && $0.value.process == active })?.value
        {
            desktop.show(at: frame, .front)
            launcher.send(.yield(to: worker))
            return
        }
        let numbers = state.appWindowNumbers
        let front = (NSWindow.windowNumbers(options: [.allApplications]) ?? []).map(\.intValue).first {
            numbers.contains($0)
        }
        desktop.show(at: frame, .above(front))
        NSApp.requestUserAttention(.informationalRequest)
    }

    // MARK: - The agent's watch (ADR-0249 points 5 and 14)

    // Again and again while it is on: the lock screen, the elevation prompt, the sign-in screen and an agent that does
    // not answer or whose connection closed show the desktop until a list comes again; any other failure ends the view.
    private func startWatching() {
        watching?.cancel()
        let runner = runner
        watching = Task { [weak self] in
            var generation: UInt64?
            while !Task.isCancelled {
                self?.run { state in
                    state.watchStarted(waiting: Self.watchWait, at: .now)
                    return []
                }
                do {
                    let list = try await runner.watchDesktop(after: generation, waiting: Self.watchWait)
                    guard !Task.isCancelled, let self else { return }
                    generation = list.generation
                    noteLeftOut(list)
                    #if DEBUG
                        appsOnlyCheck?.listed(list)
                        if watchNoted != "listed" {
                            watchNoted = "listed"
                            appsOnlyCheck?.note("listed \(list.windows.count) windows, the first in a while")
                        }
                    #endif
                    if let size = pointer.size {
                        run { $0.displayShown(width: size.width, height: size.height, at: .now) }
                    }
                    run { $0.listed(list, at: .now) }
                } catch {
                    guard !Task.isCancelled, let self else { return }
                    let failure = AppsOnlyState.WatchFailure(error)
                    #if DEBUG
                        if watchNoted != "\(failure)" {
                            watchNoted = "\(failure)"
                            appsOnlyCheck?.note("watch failed: \(failure)")
                        }
                    #endif
                    switch failure {
                    case .failed(let reason):
                        log("The app windows end: \(reason)")
                    case .unanswered where state.cover == nil:
                        log("The desktop shows while the agent does not answer: \(error)")
                    default:
                        break
                    }
                    run { $0.watchFailed(failure, at: .now) }
                    guard isOn else { return }
                    generation = nil
                    try? await Task.sleep(for: Self.retryAfterFailure)
                }
            }
        }
    }

    // The 64 windows nearest the top show; the log names how many more the guest has.
    private func noteLeftOut(_ list: GuestWindowList) {
        let count = max(0, list.windows.count - SeamlessPolicy.maximumShown)
        guard count != leftOut else { return }
        leftOut = count
        if count > 0 {
            log("The app windows leave out \(count) of the guest's windows, below the 64 nearest the top")
        }
    }

    private func stopWatching() {
        watching?.cancel()
        watching = nil
        fullScreenWait?.cancel()
        fullScreenWait = nil
    }

    // MARK: - Hosts (ADR-0249 points 8 and 13)

    // The worker's own host comes with its first windows.
    private func session(for host: Host) -> (any AppsOnlyHostSession)? {
        if let session = sessions[host] { return session }
        guard host == .worker else { return nil }
        do {
            let session = try WorkerHostSession(build: build, machineName: model.name) { [weak self] message in
                self?.received(message, from: .worker)
            }
            sessions[.worker] = session
            frames.add(.worker)
            return session
        } catch {
            log("The worker's app windows did not open: \(error)")
            return nil
        }
    }

    // osmatesd's endpoint for a launcher of the app, once the view is on (ADR-0249 point 13). osmatesd asked the view
    // to open the app before, for a launcher the person started.
    func endpoint(app: String?, opened: Bool) throws -> SeamlessEndpoint {
        guard let app else {
            throw ServiceError.invalidInput("The worker's own app windows take no session.")
        }
        guard state.phase == .on else {
            throw ServiceError.guestFeatureUnavailable(state.reason ?? "\(model.name) does not show its apps alone.")
        }
        return SeamlessEndpoint(launchers.endpoint(for: app))
    }

    // A launcher's session whose hello was its app's and this build's: its app's windows go there. One that comes
    // while an earlier one of the app is still on takes over from it.
    private func launcherConnected(_ session: LauncherHostSession) {
        let host = Host.launcher(app: session.app)
        if let earlier = sessions[host], earlier !== session {
            frames.remove(host)
            cursor.forget(host)
            earlier.end(reason: "Another copy of the app opened.")
        }
        sessions[host] = session
        frames.add(host)
        #if DEBUG
            appsOnlyCheck?.note("launcher session of \(session.app)")
        #endif
        run { $0.sessionConnected(app: session.app, at: .now) }
    }

    // The launcher quit or its session failed; a session the view already ended or replaced says nothing more.
    private func launcherDisconnected(_ session: LauncherHostSession) {
        let host = Host.launcher(app: session.app)
        guard sessions[host] === session else { return }
        frames.remove(host)
        cursor.forget(host)
        sessions[host] = nil
        run { $0.sessionEnded(app: session.app, at: .now) }
    }

    private func received(_ message: HostMessage, from session: LauncherHostSession) {
        let host = Host.launcher(app: session.app)
        guard sessions[host] === session else { return }
        received(message, from: host)
    }

    // An app with a launcher showed a window while its launcher is not running: osmatesd opens it without activating
    // it, and its windows wait for it 2 s.
    private func openLauncher(_ app: String) {
        guard let catalog else { return run { $0.launcherFailed(app: app, at: .now) } }
        let machine = model.spec.id
        Task { [weak self] in
            do {
                try await catalog.openLauncher(of: app, on: machine)
            } catch {
                self?.log("osmatesd did not open the launcher of an app: \(error)")
                self?.run { $0.launcherFailed(app: app, at: .now) }
            }
        }
    }

    private func end(_ host: Host, reason: String?) {
        frames.remove(host)
        cursor.forget(host)
        sessions.removeValue(forKey: host)?.end(reason: reason)
    }

    // Whether one of the app windows of any host is key, which the clipboard follows as the machine window's
    // (ADR-0045).
    var hasKeyWindow: Bool {
        state.appWindowIsKey || (sessions[.worker] as? WorkerHostSession)?.hasKeyWindow == true
    }

    // Whether the worker's own app window is key, whose Edit > Paste the worker's menu runs.
    var workerWindowIsKey: Bool {
        (sessions[.worker] as? WorkerHostSession)?.hasKeyWindow == true
    }

    private func followKey() {
        let isKey = hasKeyWindow
        guard isKey != toldKey else { return }
        toldKey = isKey
        machine?.appWindowsKeyChanged()
    }

    func received(_ message: HostMessage, from host: Host) {
        switch message {
        case .hello:
            break
        case .paste(let paste):
            pasted(paste, from: host)
        case .windows(let windows):
            let reports = windows.map(AppsOnlyWire.report)
            #if DEBUG
                appsOnlyCheck?.hostReported(reports)
            #endif
            run { $0.hostReported(host, reports, at: .now) }
        case .active(let isActive):
            // While the desktop is not the person's, its window takes the keys, so a launcher made active hands over.
            if isActive, host != .worker, desktop.isShown {
                sessions[host]?.send(.yield(to: ProcessInfo.processInfo.processIdentifier))
            }
            run { $0.hostActive(host, isActive) }
        case .pointer(let event):
            cursor.pointerMoved(in: host)
            run { $0.pointer(host, AppsOnlyWire.pointer(event), at: .now) }
        case .key(let key):
            guard let routed = AppsOnlyWire.key(key) else { return }
            run {
                $0.key(
                    host, routed.event, serial: key.serial, window: key.window, macModifiers: routed.macModifiers,
                    at: .now)
            }
        case .act(let window, let action):
            run { $0.windowAction(host, window: window, AppsOnlyWire.action(action)) }
        case .quitApp:
            run { $0.quitApp(host, at: .now) }
        case .released(let slot, let number):
            frames.released(by: host, slot: slot, number: number)
        case .leave:
            run { $0.leave() }
        }
    }

    // MARK: - The guest's windows (ADR-0249 points 9 and 10)

    private func readMacOrder() {
        guard isOn else { return }
        let numbers = (NSWindow.windowNumbers(options: [.allApplications]) ?? []).map(\.intValue)
        run { $0.macOrder(numbers, at: .now) }
    }

    private func arrange(_ order: [UInt64]) {
        let runner = runner
        Task { [weak self] in
            do {
                let generation = try await runner.arrangeDesktop(order)
                self?.run { $0.arranged(generation: generation, at: .now) }
            } catch {
                self?.log("The guest's windows were not arranged: \(error)")
                self?.run { $0.arranged(generation: nil, at: .now) }
            }
        }
    }

    private func act(on window: UInt64, _ action: GuestWindowAction) {
        let runner = runner
        Task { [weak self] in
            var result: GuestWindowActResult?
            do {
                result = try await runner.act(onGuestWindow: window, action)
            } catch {
                self?.log("The guest's window did not take \(action): \(error)")
            }
            #if DEBUG
                self?.appsOnlyCheck?.acted(on: window, action, done: result?.done)
            #endif
            self?.run { $0.acted(on: window, action, result) }
        }
    }

    private func open(_ app: String) {
        let runner = runner
        #if DEBUG
            appsOnlyCheck?.note("apps/open \(app)")
        #endif
        Task { [weak self] in
            do {
                try await runner.openGuestApp(app)
                #if DEBUG
                    self?.appsOnlyCheck?.note("apps/open \(app) answered")
                #endif
            } catch {
                self?.log("The guest did not open the app: \(error)")
                #if DEBUG
                    self?.appsOnlyCheck?.note("apps/open \(app) failed: \(error)")
                #endif
            }
        }
    }

    // MARK: - The guest's apps (ADR-0249 point 12)

    // While the view is on: a new list goes to osmatesd, which writes the launchers and says which apps have one, one
    // each 30 s at most, the latest; the setting off has none. The lock screen and the like wait; an agent without
    // apps/list has no launchers.
    private func startApps() {
        guard appsLoop == nil else { return }
        let runner = runner
        let catalog = catalog
        appsLoop = Task { [weak self] in
            var digest: String?
            while !Task.isCancelled {
                do {
                    let list = try await runner.guestApps(after: digest, waiting: Self.appsWait)
                    guard !Task.isCancelled, let self else { return }
                    digest = list.digest
                    apps = list.apps
                    let on = await runner.launchersOn
                    guard let catalog else { continue }
                    switch launcherSyncs.turn(digest: list.digest, on: on, at: .now) {
                    case .done:
                        continue
                    case .at(let instant):
                        try? await Task.sleep(until: instant)
                        digest = nil
                        continue
                    case .now:
                        launcherSyncs.begin(at: .now)
                    }
                    let launchers = try await runner.launchers(for: list, with: catalog)
                    guard !Task.isCancelled else { return }
                    launcherSyncs.done(digest: list.digest, on: on)
                    run { $0.launchersChanged(launchers, at: .now) }
                } catch {
                    guard !Task.isCancelled else { return }
                    if case .guestFeatureUnavailable? = error as? ServiceError {
                        self?.log("The guest lists no apps, so its windows stay in the worker: \(error)")
                        return
                    }
                    self?.log("The guest's apps were not followed: \(error)")
                    digest = nil
                    try? await Task.sleep(for: Self.appsRetry)
                }
            }
        }
    }

    // The Dock menu's Open App, by name.
    var openAppItems: [AppsOnlyApps.MenuItem] {
        isOn ? AppsOnlyApps.menu(apps) : []
    }

    func openApp(_ app: String) {
        run { $0.openApp(app, at: .now) }
    }

    // MARK: - The clipboard (ADR-0045, ADR-0249 point 11)

    // Paste in a launcher's Edit menu, which read the pasteboard in its action.
    private func pasted(_ paste: WirePaste, from host: Host) {
        guard canPaste else {
            sessions[host]?.send(.beep)
            return
        }
        let changeCount = pasteboard.changeCount
        Task { [weak self] in
            let content = await AppsOnlyApps.pasted(
                text: paste.text, image: paste.image, files: paste.files, concealed: paste.concealed,
                changeCount: changeCount)
            self?.paste(content)
        }
    }

    // Edit > Paste in one of the worker's own app windows, which reads the pasteboard here, as the machine window's does.
    func pasteInWorkerWindow() {
        let read = pasteboard.readForPaste()
        Task { [weak self] in
            let content = await read.pasted()
            self?.paste(content)
        }
    }

    var canPaste: Bool {
        isOn && (model.report.clipboard.map { $0.sharing.carriesToGuest && $0.channel.isReady } ?? false)
    }

    // The guest's paste keys reach the key window's guest window: it is focused first when they would not.
    private func paste(_ content: PastedContent) {
        let focus = state.pasteFocus
        let runner = runner
        let model = model
        Task { [weak self] in
            await model.personUsedWindow()
            if let focus {
                let result = try? await runner.act(onGuestWindow: focus, .focus)
                self?.run { $0.acted(on: focus, .focus, result) }
            }
            await model.paste(content)
        }
    }

    // MARK: - The person's pointer (ADR-0249 point 11)

    private func send(_ input: AppsOnlyPointer) {
        switch input {
        case .move(let point): pointer.move(to: point)
        case .press(let button, let point):
            #if DEBUG
                appsOnlyCheck?.inputHanded()
            #endif
            pointer.press(button, at: point)
        case .release(let button, let point): pointer.release(button, at: point)
        case .scroll(let deltaX, let deltaY, let isPrecise, let begins, let pixelsPerPoint, let point):
            pointer.scroll(
                deltaX: deltaX, deltaY: deltaY, isPrecise: isPrecise, begins: begins, pixelsPerPoint: pixelsPerPoint,
                at: point)
        case .pinch(let magnification, let begins, let ends, let point):
            pointer.pinch(magnification: magnification, begins: begins, ends: ends, at: point)
        }
    }

    private func personUsed() {
        let model = model
        Task { await model.personUsedWindow() }
    }

    #if DEBUG
        // The guest checks open an app through apps/open, as the view does for a launcher.
        func openForCheck(_ app: String) async throws {
            try await runner.openGuestApp(app)
        }

        // The agent's methods, as the view calls them, for the checks of point 5.
        var runnerForCheck: VirtualMachineRunner { runner }

        // A key into the machine's keyboard as the machine window's input hands it, for the latency baseline.
        func keysForCheck(_ transition: KeyTransition) {
            keys(transition)
        }
    #endif

    private static func rect(_ rect: NSRect) -> MacRect {
        MacRect(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height)
    }

    private static func rect(_ rect: MacRect) -> NSRect {
        NSRect(x: rect.x, y: rect.y, width: rect.width, height: rect.height)
    }
}
