import AppKit
import OSMatesApplication
import OSMatesContracts
import OSMatesDomain
import OSMatesFUSE
import OSMatesGuestAgent
import OSMatesHypervisor
import OSMatesPlatform
import OSMatesPresentation
import OSMatesStorage
import OSMatesVirtualization
import OSMatesVision
import OSMatesXPC
import Synchronization
import Virtualization
import os

final class WorkerAppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let logger = Logger(subsystem: "com.osmates.OSMates", category: "worker")
    private var runner: VirtualMachineRunner?
    private var model: MachineWindowModel?
    // False for `vm start --no-window`: the window is built, and the Dock icon or Show Window opens it (ADR-0071).
    private var opensWindow = true
    private var windowController: MachineWindowController?
    private let pasteboard = SystemPasteboard()
    private let connection = DaemonConnection.worker()
    private var copiesOut = 0
    // osmatesd asked the worker to end, or the person quit it: the window goes with the machine (ADR-0048).
    private var isTerminating = false
    // A Quit answered once the machine has stopped, unless the stop comes to wait for Windows first (ADR-0060).
    private var pendingQuit = false
    private var terminationSignal: TerminationSignal?
    // osmatesd's showWindow came, for a window made now or later: the person asked for it (ADR-0074).
    private var attentionAsked = false
    // The app in use before the worker, which the log names when the worker becomes active without the person.
    private var appBefore = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
    private var activations: (any NSObjectProtocol)?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // A worker macOS relaunched at login would have no machine; a suspended one waits for its start (ADR-0064).
        NSApp.disableRelaunchOnLogin()
        guard let id = WorkspaceWorkerLauncher.machine(fromArguments: ProcessInfo.processInfo.arguments) else {
            logger.fault("The worker was launched without \(WorkspaceWorkerLauncher.machineArgument, privacy: .public)")
            NSApp.terminate(nil)
            return
        }
        let coordinator = XPCWorkerCoordinator(connection: connection)
        // The worker is a client of osmatesd on the same connection, for what osmatesd owns (ADR-0048).
        let service = XPCVirtualMachineService(connection: connection)
        // The worker runs from OSMates.app/Contents/Helpers.
        let resources = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Resources", directoryHint: .isDirectory)
        // Both engines copy running disks in their holds and separate shared ones before the guest runs (ADR-0053),
        // and write their consoles' logs off the guest's threads (ADR-0073).
        let diskImages = APFSDiskImageCopier()
        let networks = NetworkBinder(coordinator: coordinator)
        let consoleLogs = FileConsoleLogs()
        #if DEBUG
            // Suites pause a machine for room on the Mac's own volume by raising its reserve's base, and a probe's
            // control row attaches a machine's disks as the framework does by default (ADR-0073, FX-20).
            let testVolumeReserve = TestVolumeReserve()
            let reserve: @Sendable (VirtualMachineID) -> UInt64 = { testVolumeReserve.base(of: $0) }
            let diskCaching: @Sendable (VirtualMachineID) -> VZDiskImageCachingMode? = { machine in
                let machines = UserDefaults.standard.stringArray(forKey: "TestAutomaticDiskCaching") ?? []
                return machines.contains(machine.description) ? .automatic : nil
            }
        #else
            let reserve: @Sendable (VirtualMachineID) -> UInt64 = { _ in HostRoom.reserve }
            let diskCaching: @Sendable (VirtualMachineID) -> VZDiskImageCachingMode? = { _ in nil }
        #endif
        let virtualization = VirtualizationEngine(
            bindNetwork: { attachment, lease, system in
                try await networks.bind(attachment, lease: lease, system: system)
            },
            presentDisplay: { [weak self] view, _, input in self?.present(view, input: input) },
            guestAgent: VirtualizationEngine.GuestAgentEndpoint(
                port: GuestAgentChannel.port, setUpPort: GuestAgentChannel.setUpPort
            ) { connection, frozenTime in
                try await GuestAgentClient.connect(over: connection, frozenTime: frozenTime)
            },
            macGuestTools: resources.appending(path: "MacGuestTools", directoryHint: .isDirectory),
            diskImages: diskImages,
            checkShareFolder: { share, protected, others in
                try FUSEServer.checkFolder(share, outside: protected, others: others).get()
            },
            consoleLogs: consoleLogs, reserve: reserve, diskCaching: diskCaching
        )
        raiseOpenFileLimit()
        let power = HostPowerSource()
        #if DEBUG
            // The Windows suite checks that the guest agent finds its port by name alone, on its clone only (ADR-0057).
            let testSerialPortID: @Sendable (VirtualMachineID) -> USBDeviceID? = { [logger = self.logger] machine in
                let ids = UserDefaults.standard.dictionary(forKey: "TestSerialPortIDs")
                guard let id = (ids?[machine.description] as? String).flatMap(USBDeviceID.init) else { return nil }
                logger.notice("The serial port has the test IDs \(id, privacy: .public)")
                return id
            }
        #else
            let testSerialPortID: @Sendable (VirtualMachineID) -> USBDeviceID? = { _ in nil }
        #endif
        let engine = EngineRouter([
            .virtualization: virtualization,
            .hypervisor: HypervisorEngine(
                presentDisplay: { [weak self] view, _, keys in
                    self?.present(view, input: EngineDisplayInput(view: view, keys: keys))
                },
                bindNetwork: networks.link,
                connectGuestAgent: { connection, frozenTime in
                    try await GuestAgentClient.connect(over: connection, frozenTime: frozenTime)
                },
                makeFileServer: Self.makeFileServer,
                dropFiles: { [weak self] files, point in self?.drop(files, at: point) },
                dragOut: HypervisorEngine.DragOut(
                    take: { [weak self] point in await self?.takeDrag(at: point) ?? [] },
                    copy: { [weak self] file, url in try await self?.copyDragged(file, to: url) }),
                powerSource: HypervisorEngine.PowerSource(battery: power.battery, onChange: power.onChange),
                diskImages: diskImages, consoleLogs: consoleLogs, serialPortID: testSerialPortID),
        ])
        let guestAgents = Result { try GuestAgentPackages.load(from: resources) }.mapError { error in
            ServiceError.guestAgentUnavailable("The app's guest agents cannot be read: \(error)")
        }
        if case .failure(let error) = guestAgents {
            logger.error("\(String(describing: error), privacy: .public)")
        }
        let logger = logger
        // HostFiles writes only along a path without a link, and /var is one.
        let files = HostFiles()
        let folder = FileManager.default.temporaryDirectory.appending(path: "OSMates Clipboard/\(id)").path
        let clipboard = ClipboardHost(
            pasteboard: pasteboard, files: files, folder: (try? files.resolve(folder).path) ?? folder)
        // An installation holds its staging bundle's lock for as long as the worker runs (ADR-0063).
        let runner = VirtualMachineRunner(
            id: id, worker: getpid(), coordinator: coordinator, engine: engine, hostNetwork: SystemHostNetwork(),
            bundleLock: FileBundleLock(),
            guestAgents: guestAgents, workerLog: { try ProcessLog.entries() },
            log: { logger.notice("\($0, privacy: .public)") }, clipboardHost: clipboard,
            screenReader: VisionTextRecognizer(), capacity: FileMachineStore.volume(holding:),
            suspensions: FileSuspensionStore(), hostBuild: ProcessInfo.processInfo.operatingSystemVersionString,
            listening: LoopbackListeners(), socketPairs: SocketPairs.make,
            showWindow: { [weak self] in await self?.personAskedForTheWindow() },
            shareEvents: ShareEventReplay.Host(watcher: FSEventsFolderWatcher(), files: files))
        activations = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] notification in
            let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            guard let application, application != .current else { return }
            let identifier = application.bundleIdentifier
            MainActor.assumeIsolated { self?.appBefore = identifier }
        }
        self.runner = runner
        watchForTermination(of: runner)
        Task {
            for await report in await runner.reports() where StopPolicy.quitReply(report) == .cancel {
                refusePendingQuit()
            }
        }

        // When osmatesd exits, the machine keeps running and rejoins the supervisor that launchd starts next.
        Task {
            for await _ in coordinator.interruptions {
                logger.notice("Lost the connection to osmatesd; rejoining")
                await self.runner?.rejoin()
                _ = try? await self.model?.learnTraits()
            }
        }
        Task {
            do {
                let assignment = try await runner.checkIn()
                opensWindow = assignment.opensWindow
                // An installation's window never stays: the worker ends with its creation (ADR-0063).
                let model = MachineWindowModel(
                    spec: assignment.spec, runner: runner, service: service, worker: getpid(),
                    origin: assignment.isInstallation ? .installation : nil)
                self.model = model
                Task { await model.follow() }
                Task { _ = try? await model.learnTraits() }
                DockPresence.show(for: assignment.spec)
                NSApp.mainMenu = MainMenu.make(traits: model.traits, clipboardDelegate: self)
                // App Nap throttles a hidden worker; without .latencyCritical it still clamps it (ADR-0053).
                let activity = ProcessInfo.processInfo.beginActivity(
                    options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                    reason: "Runs a virtual machine")
                await runner.run(assignment)
                ProcessInfo.processInfo.endActivity(activity)
            } catch {
                logger.error("Check-in failed: \(String(describing: error), privacy: .public)")
            }
            await machineStopped()
        }
    }

    // A window on screen stays after a stop from itself or the guest, with Start; otherwise the worker ends with the
    // machine, as after a forced stop through osmatesd, and so does a machine still starting, which only the end of its
    // process stops (ADR-0078).
    private func machineStopped() async {
        let endsWorker = await runner?.stopEndsWorker ?? false
        if !isTerminating, !endsWorker {
            _ = try? await model?.learnTraits()
        }
        let isRunning = await model?.machineIsRunning ?? false
        guard let model, let windowController, let window = windowController.window,
            StopPolicy.keepsWindow(
                isTerminating: isTerminating || endsWorker, windowIsVisible: window.isVisible && !window.isMiniaturized,
                traits: model.traits, machineIsRunning: isRunning)
        else {
            runner = nil
            NSApp.terminate(nil)
            return
        }
        await runner?.show(agentPointer: nil)
        windowController.showStopped()
        await model.releaseMachine()
        runner = nil
        windowController.handOver = { [weak self] worker in self?.handOver(to: worker) }
        // A start from the CLI or the library also ends this window, once its new worker runs the machine or ended its
        // start, and so does the machine's deletion.
        Task {
            while (try? await model.waitUntilReplaced()) == nil {
                // osmatesd may have restarted; the next one is asked.
                try? await Task.sleep(for: .seconds(2))
            }
            NSApp.terminate(nil)
        }
    }

    // The new worker opens its window in this one's place; a start from here passes the person on to it.
    private func handOver(to worker: Int32) {
        if let application = NSRunningApplication(processIdentifier: worker) {
            NSApp.yieldActivation(to: application)
            application.activate(from: .current)
        }
        NSApp.terminate(nil)
    }

    // The shares' file server keeps a descriptor for each folder it serves and each file the guest has open (ADR-0043).
    private func raiseOpenFileLimit() {
        var limit = rlimit()
        var systemLimit: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard getrlimit(RLIMIT_NOFILE, &limit) == 0,
            sysctlbyname("kern.maxfilesperproc", &systemLimit, &size, nil, 0) == 0
        else { return }
        limit.rlim_cur = min(limit.rlim_max, rlim_t(systemLimit))
        if setrlimit(RLIMIT_NOFILE, &limit) != 0 {
            logger.error(
                "The worker's open-file limit stays at its default: \(String(cString: strerror(errno)), privacy: .public)"
            )
        }
    }

    private static let makeFileServer: @Sendable () -> HypervisorEngine.FileServer = {
        let server = FUSEServer()
        return HypervisorEngine.FileServer(
            maximumRequest: FUSEServer.maximumRequest, maximumReply: FUSEServer.maximumReply,
            handle: { request, reply in server.handle(request, reply: reply) }, endSession: server.endSession,
            setShares: { shares, protected in server.setShares(shares, outside: protected) },
            saveSession: server.saveSession, restoreSession: server.restoreSession)
    }

    // A drop puts the person's files into the guest, so it takes the machine from an agent that drives it first
    // (ADR-0085).
    private func drop(_ files: [URL], at point: DisplayPoint) {
        guard let runner else { return }
        let paths = files.map { $0.path(percentEncoded: false) }
        windowController?.showDrop(
            files.count == 1
                ? String(localized: "Dropping 1 item in the guest")
                : String(localized: "Dropping \(files.count) items in the guest"))
        Task { [weak self] in
            await runner.personUsedWindow()
            do {
                let effect = try await runner.drop(paths, at: point) { [weak self] fraction in
                    await self?.windowController?.showDrop(
                        Self.progress(String(localized: "Copying to the guest"), fraction))
                }
                self?.windowController?.showDrop(
                    effect == .none ? String(localized: "Nothing in the guest took the dropped files") : nil)
            } catch {
                self?.windowController?.showDrop(nil)
                self?.windowController?.alert(
                    String(localized: "The files could not be dropped in the guest."), String(describing: error))
            }
        }
    }

    private static func progress(_ text: String, _ fraction: Double?) -> String {
        fraction.map { "\(text): \(Int($0 * 100))%" } ?? text
    }

    private func takeDrag(at point: DisplayPoint) async -> [DraggedFile] {
        guard let runner else { return [] }
        do {
            return try await runner.dragOut(at: point)
        } catch {
            windowController?.alert(
                String(localized: "The files could not be dragged out of the guest."), String(describing: error))
            return []
        }
    }

    // The person may drop several files at once, which copy together.
    private func copyDragged(_ file: GuestDraggedFile, to url: URL) async throws {
        guard let runner else { throw CocoaError(.fileWriteUnknown) }
        copiesOut += 1
        windowController?.showDrop(String(localized: "Copying from the guest"))
        defer {
            copiesOut -= 1
            if copiesOut == 0 {
                windowController?.showDrop(nil)
            }
        }
        do {
            let folder = url.path(percentEncoded: false)
            try await runner.copyDragged(file, to: (try? HostFiles().resolve(folder).path) ?? folder) {
                [weak self] fraction in
                await self?.windowController?.showDrop(
                    Self.progress(String(localized: "Copying from the guest"), fraction))
            }
        } catch {
            windowController?.alert(
                String(localized: "\(file.path) could not be copied from the guest."), String(describing: error))
            throw error
        }
    }

    // A window the person did not ask for, as one a CLI or agent start opens, waits for them (ADR-0074).
    private func present(_ view: NSView, input: any DisplayInput) {
        guard let model else { return }
        let systemShortcuts = SystemShortcuts(
            host: SymbolicHotKeys(), engine: model.traits.engine, system: model.traits.system)
        let controller = MachineWindowController(
            model: model, showing: view, input: input, pasteboard: pasteboard, systemShortcuts: systemShortcuts,
            attended: attentionAsked)
        controller.openLink = { link in Self.open(link) }
        if let window = controller.window, let runner {
            let pointer = AgentPointerOverlay(parent: window)
            controller.agentPointer = pointer
            Task { await runner.show(agentPointer: pointer) }
        }
        windowController = controller
        controller.showsForLease = opensWindow
        if opensWindow || attentionAsked {
            controller.show(activating: attentionAsked && NSApp.isActive)
        }
    }

    // In the OSMates.app the worker sits in, never another copy that registered the same scheme (ADR-0079).
    private static func open(_ link: AppLink) {
        let app = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        NSWorkspace.shared.open([link.url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration()) {
            _, error in
            if let error {
                Logger(subsystem: "com.osmates.OSMates", category: "worker").error(
                    "The app did not open \(link.url, privacy: .public): \(error.localizedDescription, privacy: .public)"
                )
            }
        }
    }

    private func personAskedForTheWindow() {
        attentionAsked = true
        windowController?.personAskedForTheWindow()
    }

    // The library's Show Window passes activation to this worker, and a click on its Dock icon reopens it; either
    // brings back a window that was closed (ADR-0047). Activated otherwise, by a click, ⌘Tab or macOS, a window the
    // person has yet to come to says how to type in it, and the log names the app in use before (ADR-0074).
    func applicationDidBecomeActive(_ notification: Notification) {
        windowController?.show(activating: true)
        if windowController?.becameActive() == true {
            logger.notice(
                "became active without the person; before it: \(self.appBefore ?? "unknown", privacy: .public)")
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        windowController?.personCame()
        windowController?.show(activating: true)
        return false
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        windowController?.dockMenu()
    }

    // Machine > Clipboard, which the window fills from the channel's state.
    func menuNeedsUpdate(_ menu: NSMenu) {
        windowController?.menuNeedsUpdate(menu)
    }

    // A Quit from the Dock or the menu, and the Mac's logout, restart or shutdown, suspend a machine that can and shut
    // any other down, until UI-11 asks first; osmatesd stops a machine through the worker's session instead
    // (ADR-0064). While a stop waits for Windows the Quit is refused, so that a logout of the Mac does not wait for it,
    // and the worker quits once the guest has powered off (ADR-0060).
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        isTerminating = true
        guard let runner else { return .terminateNow }
        if let model, StopPolicy.quitReply(model.report) == .cancel {
            Task { await runner.shutDown() }
            return .terminateCancel
        }
        pendingQuit = true
        Task {
            await runner.quit()
            guard pendingQuit else { return }
            pendingQuit = false
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    private func refusePendingQuit() {
        guard pendingQuit else { return }
        pendingQuit = false
        NSApp.reply(toApplicationShouldTerminate: false)
    }

    // Force Quit sends SIGTERM, which would end the vCPUs with the process: the machine stops as by a forced stop, its
    // disks written, and osmatesd hears why before the worker exits (ADR-0060).
    private func watchForTermination(of runner: VirtualMachineRunner) {
        let logger = logger
        terminationSignal = TerminationSignal(bound: VirtualMachineRunner.longestTermination) { @Sendable in
            logger.notice("The worker was terminated; turning the machine off")
            await runner.terminate()
        }
    }
}

#if DEBUG
    // The base of a machine's reserve of room that a suite sets with `defaults write com.osmates.OSMates.Worker
    // TestVolumeReserve -dict-add <machine id> <bytes>`, observed while the worker runs (ADR-0073).
    nonisolated private final class TestVolumeReserve: NSObject, Sendable {
        private let bases = Mutex<[String: UInt64]>([:])
        nonisolated(unsafe) private var observation: NSKeyValueObservation?

        override init() {
            super.init()
            read()
            observation = UserDefaults.standard.observe(\.testVolumeReserve) { [weak self] _, _ in self?.read() }
        }

        private func read() {
            let values = UserDefaults.standard.dictionary(forKey: "TestVolumeReserve") ?? [:]
            bases.withLock { bases in
                bases = values.compactMapValues {
                    ($0 as? NSNumber)?.uint64Value ?? ($0 as? String).flatMap(UInt64.init)
                }
            }
        }

        func base(of machine: VirtualMachineID) -> UInt64 {
            bases.withLock { $0[machine.description] } ?? HostRoom.reserve
        }
    }

    // Key-value observing follows a default by its name, which the property's Objective-C name is.
    extension UserDefaults {
        @objc(TestVolumeReserve) nonisolated dynamic fileprivate var testVolumeReserve: [String: Any]? {
            dictionary(forKey: "TestVolumeReserve")
        }
    }
#endif
