import AppKit
import CryptoKit
import OSMatesAccessories
import OSMatesApplication
import OSMatesContracts
import OSMatesDomain
import OSMatesEgress
import OSMatesFUSE
import OSMatesGuestAgent
import OSMatesHypervisor
import OSMatesInterface
import OSMatesPlatform
import OSMatesPresentation
import OSMatesScanout
import OSMatesStorage
import OSMatesVideo
import OSMatesVirgl
import OSMatesVirtualization
import OSMatesVision
import OSMatesXPC
import Synchronization
import Virtualization
import os

final class WorkerAppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSMenuItemValidation {
    private let logger = Logger(subsystem: "com.osmates.OSMates", category: "worker")
    private var runner: VirtualMachineRunner?
    private var model: MachineWindowModel?
    // False for `vm start --no-window`: the window is built, and the Dock icon or Show Window opens it (ADR-0071).
    private var opensWindow = true
    private var windowController: MachineWindowController?
    // A machine's displays after the first, each in a window of its own (ADR-0188), which the machine's keys reach
    // (ADR-0226).
    private var displayWindows = DisplayWindowSet(count: 1)
    private var displayControllers: [Int: DisplayWindowController] = [:]
    // View > Enter Full Screen on All Displays over the machine's windows (ADR-0226).
    private var allDisplays: AllDisplaysController?
    // The Mac's macOS as osmatesd assigned the run, which says whether the machine shows more than one display.
    private var hostMacOS: HostMacOS?
    private var machineKeys: (@Sendable (KeyTransition) -> Void)?
    // A display's window said once in this run why the guest takes no pointer through it.
    private var toldPointerAccess = false
    private let pasteboard = SystemPasteboard()
    // The worker's build, read from the app three folders above its bundle, which every message carries (ADR-0093).
    private let own = AppSignature.ownBuild(
        launchedFrom: AppSignature.launchPath(workerBundle: Bundle.main.bundleURL))
    private lazy var connection = DaemonConnection.worker(build: own.signature)
    private var copiesOut = 0
    // A quit ends the machine: the window goes with it (ADR-0048).
    private var isTerminating = false
    // Where the worker is with a quit, the question it shows, and whether it decided to end (ADR-0091).
    private var quitProgress = QuitProgress.idle
    private var question: QuitQuestionAlert?
    // The note that a chosen suspend failed, which goes when the worker ends.
    private var failure: QuitQuestionAlert?
    private var endsNow = false
    private var terminationSignal: TerminationSignal?
    // osmatesd's showWindow came, for a window made now or later: the person asked for it (ADR-0074).
    private var attentionAsked = false
    // The app in use before the worker, which the log names when the worker becomes active without the person.
    private var appBefore = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
    private var activations: (any NSObjectProtocol)?
    // View > Show Apps Only of a Windows machine on the engine (ADR-0249).
    private var appsOnly: AppsOnlyController?
    // osmatesd's launchers of the guest's apps, which the worker reports the apps to and asks to open.
    private var launcherCatalog: (any LauncherCatalog)?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // A worker macOS relaunched at login would have no machine; a suspended one waits for its start (ADR-0064).
        NSApp.disableRelaunchOnLogin()
        guard let id = WorkspaceWorkerLauncher.machine(fromArguments: ProcessInfo.processInfo.arguments) else {
            logger.fault("The worker was launched without \(WorkspaceWorkerLauncher.machineArgument, privacy: .public)")
            NSApp.terminate(nil)
            return
        }
        // OSMates was updated while the worker started: it builds no machine of a build it cannot tell.
        guard let build = own.build else {
            logger.notice("OSMates was updated while the worker started; it ends before building the machine")
            NSApp.terminate(nil)
            return
        }
        let coordinator = XPCWorkerCoordinator(connection: connection)
        launcherCatalog = coordinator
        // The worker is a client of osmatesd on the same connection, for what osmatesd owns (ADR-0048).
        let service = XPCVirtualMachineService(connection: connection)
        // The worker runs from OSMates.app/Contents/Helpers.
        let resources = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Resources", directoryHint: .isDirectory)
        // Both engines copy running disks in their holds and separate shared ones before the guest runs (ADR-0053),
        // and write their consoles' logs off the guest's threads (ADR-0073).
        let diskImages = APFSDiskImageCopier()
        // The one routine that opens a disc's image, for the runner and both engines (ADR-0152).
        let discImages = HostDiscImages()
        // One filter for the machine's run, which starts with nothing allowed; the runner gives it the spec's policy
        // before the machine is made (ADR-0086).
        let egress = EgressFilter(machine: id, resolver: SystemNameResolver(), routeMTU: SystemRouteMTU())
        // Read before each filtered link and followed for the run (ADR-0153).
        let hostAddresses = HostAddressMonitor { [logger = self.logger] in logger.notice("\($0, privacy: .public)") }
        let networks = NetworkBinder(
            coordinator: coordinator, filter: egress, hostAddresses: hostAddresses, hostNetwork: SystemHostNetwork())
        let consoleLogs = FileConsoleLogs()
        #if DEBUG
            // Suites pause a machine for room on the Mac's own volume by raising its reserve's base, and a probe's
            // control row attaches a machine's disks as the framework does by default (ADR-0073). The disk format
            // measurement attaches an ASIF image in place of a machine's root disk (ADR-0124).
            let testVolumeReserve = TestVolumeReserve()
            let reserve: @Sendable (VirtualMachineID) -> UInt64 = { testVolumeReserve.base(of: $0) }
            let diskCaching: @Sendable (VirtualMachineID) -> VZDiskImageCachingMode? = { machine in
                let machines = UserDefaults.standard.stringArray(forKey: "TestAutomaticDiskCaching") ?? []
                return machines.contains(machine.description) ? .automatic : nil
            }
            let rootDiskImage: @Sendable (VirtualMachineID) -> URL? = { machine in
                let images = UserDefaults.standard.dictionary(forKey: "TestASIFRootDisks")
                return (images?[machine.description] as? String).map { URL(filePath: $0) }
            }
        #else
            let reserve: @Sendable (VirtualMachineID) -> UInt64 = { _ in HostRoom.reserve }
            let diskCaching: @Sendable (VirtualMachineID) -> VZDiskImageCachingMode? = { _ in nil }
            let rootDiskImage: @Sendable (VirtualMachineID) -> URL? = { _ in nil }
        #endif
        let makeVideo: VirtualizationEngine.VideoMaker = { file, width, height, limits, frames in
            try DisplayVideo(file: file, width: width, height: height, limits: limits, frames: frames)
        }
        // A paired Mac's views: the guest's own capture on Virtualization.framework, the framebuffer on the engine
        // (ADR-0174 point 3).
        let makeGuestViews: VirtualizationEngine.ViewSourceMaker = { connect, display in
            GuestScreenSource(
                open: {
                    do {
                        return try await GuestScreenCapture.open(
                            over: try await connect(),
                            settings: GuestScreenCapture.Settings(maximumPixels: ViewStream.maximumPixels))
                    } catch GuestScreenCapture.Failure.agentTooOld {
                        throw CaptureOpenFailure.agentTooOld
                    }
                }, display: display)
        }
        let makeEngineViews: HypervisorEngine.ViewSourceMaker = { frames, display in
            EngineViewSource(frames: frames, display: display)
        }
        // ANGLE's libraries, which the worker's bundle embeds, load only for a machine with the accelerated GPU, and
        // the render server starts only for it, on either engine.
        let frameworks =
            Bundle.main.privateFrameworksURL
            ?? Bundle.main.bundleURL.appending(path: "Contents/Frameworks", directoryHint: .isDirectory)
        let renderServer = RenderServer.inBundle(Bundle.main.bundleURL)
        #if DEBUG
            // A suite has a machine's renderer fail to start, so that its run keeps the 2D GPU (ADR-0193 point 2).
            let rendererFails =
                (UserDefaults.standard.stringArray(forKey: "TestFailingGPURenderers") ?? []).contains(id.description)
            // Direct3D 12 for the machines it names, until DXMT releases it (ADR-0193's Windows amendment).
            let direct3D12 =
                (UserDefaults.standard.stringArray(forKey: "DeveloperDirect3D12") ?? []).contains(id.description)
        #else
            let rendererFails = false
            let direct3D12 = false
        #endif
        let makeGPURenderer: HypervisorEngine.GPURendererMaker = { sharesImages in
            if rendererFails {
                throw VirglRendererError.failed("TestFailingGPURenderers names this machine")
            }
            return try VirglRenderer(
                libraries: frameworks, renderServer: renderServer, sharesImages: sharesImages, direct3D12: direct3D12)
        }
        // Windows' and macOS's windows take files dropped on them and drags carried off them alike (ADR-0043).
        let dropFiles: FileDropHandler = { [weak self] files, point in self?.drop(files, at: point) }
        let dragOut = FileDragOut(
            take: { [weak self] point, nudge in await self?.takeDrag(at: point, nudge: nudge) ?? [] },
            copy: { [weak self] file, url in try await self?.copyDragged(file, to: url) })
        // The person's devices from macOS's Virtual Machine Accessories menu, which this worker, a Dock app, follows
        // while its machine runs, and which either engine attaches (ADR-0191, ADR-0192). AccessoryAccess is macOS 27's,
        // and a run follows the assignment's macOS too (ADR-0221).
        let usbAccessories: (any USBAccessories)?
        let frameworkUSB: FrameworkUSBDevices?
        let openUSB: HypervisorEngine.USBOpener?
        if #available(macOS 27.0, *) {
            let devices = AccessoryAccessDevices()
            usbAccessories = devices
            frameworkUSB = FrameworkUSBDevices { devices.accessory($0) }
            openUSB = { try await devices.open($0) }
        } else {
            usbAccessories = nil
            frameworkUSB = nil
            openUSB = nil
        }
        let virtualization = VirtualizationEngine(
            bindNetwork: { attachment, lease, path in
                try await networks.bind(attachment, lease: lease, path: path)
            },
            presentDisplay: { [weak self] view, _, input in
                switch input {
                case .framework(let person): self?.present(view, input: person)
                case .accelerated(let pointer, let keys):
                    self?.machineKeys = keys
                    self?.present(view, input: RoutedDisplayInput(view: pointer, keys: keys))
                    self?.hook(pointer.hooks, display: 0, window: { [weak self] in self?.windowController?.window })
                }
            },
            presentFurtherDisplays: { [weak self] displays in self?.present(displays) },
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
            consoleLogs: consoleLogs, reserve: reserve, diskCaching: diskCaching, rootDiskImage: rootDiskImage,
            makeVideo: makeVideo, makeViewSource: makeGuestViews,
            sound: SoundHosts.framework(), discImages: discImages,
            makeGPURenderer: { try makeGPURenderer(false) },
            openGuestInput: { connection in try await GuestInputConnection.open(over: connection) },
            openGuestDNS: { connection in try await GuestDNSConnection.open(over: connection) },
            fileDrags: (drop: dropFiles, dragOut: dragOut),
            usbDevices: frameworkUSB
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
        #if DEBUG
            // A check's images of the worker's windows and menus in one appearance, with `defaults write
            // com.osmates.OSMates.Worker TestAppearance dark` or `light`, read as the worker starts.
            if let look = UserDefaults.standard.string(forKey: "TestAppearance") {
                NSApp.appearance = NSAppearance(named: look == "dark" ? .darkAqua : .aqua)
            }
        #endif
        // The security key asks on the machine's window, which comes forward for it (ADR-0199).
        let securityKeyQuestions = SecurityKeyQuestions { [weak self] in
            self?.windowController?.prepareForQuestion(activating: true)
        }
        let engine = EngineRouter([
            .virtualization: virtualization,
            .hypervisor: HypervisorEngine(
                presentDisplay: { [weak self] view, _, keys in
                    self?.machineKeys = keys
                    self?.present(view, input: RoutedDisplayInput(view: view, keys: keys))
                    self?.hook(view.hooks, display: 0, window: { [weak self] in self?.windowController?.window })
                    self?.makeAppsOnly(view, keys: keys)
                },
                bindNetwork: networks.link,
                guestAgent: HypervisorEngine.GuestAgentEndpoint(
                    port: GuestAgentChannel.port,
                    connect: { connection, frozenTime in
                        try await GuestAgentClient.connect(over: connection, frozenTime: frozenTime)
                    },
                    openDNS: { connection in try await GuestDNSConnection.open(over: connection) }),
                makeFileServer: Self.makeFileServer,
                dropFiles: dropFiles, dragOut: dragOut,
                powerSource: HypervisorEngine.PowerSource(battery: power.battery, onChange: power.onChange),
                diskImages: diskImages, consoleLogs: consoleLogs, serialPortID: testSerialPortID,
                sound: SoundHosts.make(machine: id, logger: logger), makeVideo: makeVideo,
                makeViewSource: makeEngineViews, engineRevision: build.engine,
                presentFurtherDisplays: { [weak self] displays in self?.present(displays) },
                openUSB: openUSB, makeGPURenderer: makeGPURenderer,
                camera: CameraHosts.make(machine: id, logger: logger),
                makeSecurityKey: SecurityKeys.maker(questions: securityKeyQuestions),
                nestedVirtualization: HypervisorNestedVirtualization(), linearTextures: MetalLinearTextures()),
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
        #if DEBUG
            // TestMemoryAllowance: a suite's allowance by machine id, read each time (ADR-0149).
            let memoryAllowance: @Sendable () -> UInt64? = { [machine = id.description] in
                let value = UserDefaults.standard.dictionary(forKey: "TestMemoryAllowance")?[machine]
                let bytes = (value as? NSNumber)?.uint64Value ?? (value as? String).flatMap(UInt64.init) ?? 0
                return bytes > 0 ? bytes : nil
            }
        #else
            let memoryAllowance: @Sendable () -> UInt64? = { nil }
        #endif
        // A machine's worker holds its bundle's lock while the machine runs, an installation's for as long as the worker
        // runs (ADR-0063, ADR-0093).
        let runner = VirtualMachineRunner(
            id: id, worker: getpid(), coordinator: coordinator, foreignLink: coordinator, engine: engine,
            hostNetwork: SystemHostNetwork(), bundleLock: FileBundleLock(),
            guestAgents: guestAgents, workerLog: { try ProcessLog.entries() },
            log: { logger.notice("\($0, privacy: .public)") }, clipboardHost: clipboard,
            screenReader: VisionTextRecognizer(), capacity: FileMachineStore.volume(holding:),
            suspensions: FileSuspensionStore(), hostBuild: SystemHostFacts.system.description,
            build: build, listening: LoopbackListeners(), socketPairs: SocketPairs.make,
            viewChannels: SocketPairs.views,
            showWindow: { [weak self] in await self?.personAskedForTheWindow() },
            seamless: SeamlessWindows(
                set: { [weak self] on, opening in
                    await self?.appsOnlyRequested(on, opening: opening)
                        ?? SeamlessState(
                            machine: id.description, on: false, windows: 0, apps: 0)
                },
                state: { [weak self] in
                    await self?.appsOnlyRequested(nil, opening: nil)
                        ?? SeamlessState(
                            machine: id.description, on: false, windows: 0, apps: 0)
                },
                endpoint: { [weak self] app, opened in
                    guard let self else { throw ServiceError.workerNotReady(id.description) }
                    return try await appsOnlyEndpoint(app, opened: opened)
                }),
            shareEvents: ShareEventReplay.Host(watcher: FSEventsFolderWatcher(), files: files),
            idleSleep: ActivityIdleSleepPrevention(), internetPath: PathMonitorInternetPath(),
            windowsDriverFiles: WindowsDriverFolder(
                url: resources.appending(path: "WindowsDrivers", directoryHint: .isDirectory)),
            hostLocale: SystemHostLocale(), processMemory: SystemProcessMemory(), memoryAllowance: memoryAllowance,
            egress: egress, egressLog: FileEgressLog(), discImages: discImages, usbAccessories: usbAccessories,
            policy: Self.policy)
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
        // Before the check-in, so that a sleep while the machine starts finds the follower (ADR-0109).
        #if DEBUG
            let sleep: any HostSleep = MergedHostSleep([SystemSleepNotices(), TestHostSleep(machine: id)])
        #else
            let sleep: any HostSleep = SystemSleepNotices()
        #endif
        let follower = HostSleepFollower(sleep: sleep, runner: runner) { logger.notice("\($0, privacy: .public)") }
        Task { await follower.run() }
        Task {
            for await report in await runner.reports() where QuitPolicy.refusesPendingQuit(report) {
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
                // The log then maps this process to its machine (ADR-0100 point 4).
                logger.notice(
                    "Worker of \(assignment.spec.name, privacy: .public) (\(assignment.spec.id.description, privacy: .public)), OSMates \(build.description, privacy: .public), \(assignment.spec.boot.engine.rawValue, privacy: .public)"
                )
                opensWindow = assignment.opensWindow
                hostMacOS = assignment.macOS
                // An installation's window never stays: the worker ends with its creation (ADR-0063).
                let model = MachineWindowModel(
                    spec: assignment.spec, runner: runner, service: service, jobs: service, worker: getpid(),
                    origin: assignment.isInstallation ? .installation : nil, discChoice: HostDiscImages.chosen)
                self.model = model
                Task { await model.follow() }
                Task { _ = try? await model.learnTraits() }
                let tile = DockTileModel(source: DockPresence.source(runner))
                Task { await tile.follow(await runner.reports()) }
                DockPresence.show(tile)
                NSApp.mainMenu = MainMenu.make(
                    traits: model.traits, offersAppsOnly: AppLaunchers.takes(assignment.spec), submenuDelegate: self)
                // App Nap throttles a hidden worker; without .latencyCritical it still clamps it (ADR-0053).
                let activity = ProcessInfo.processInfo.beginActivity(
                    options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                    reason: "Runs a virtual machine")
                await runner.run(assignment)
                hostAddresses.stop()
                ProcessInfo.processInfo.endActivity(activity)
            } catch {
                logger.error("Check-in failed: \(String(describing: error), privacy: .public)")
            }
            await machineStopped()
        }
    }

    // A window on screen stays after a stop from itself or the guest, with Start; otherwise the worker ends with the
    // machine, as after a forced stop through osmatesd, and so does a machine still starting, which only the end of its
    // process stops (ADR-0078). A machine that ends while a Quit asks ends the question and the worker; one a Quit ended
    // ends the worker once that Quit kept the person's choice (ADR-0091).
    private func machineStopped() async {
        await model?.quitSettled()
        if quitProgress == .asking {
            closeQuestion()
            isTerminating = true
        }
        let endsWorker = await runner?.stopEndsWorker ?? false
        if !isTerminating, !endsWorker {
            _ = try? await model?.learnTraits()
        }
        let isRunning = await model?.machineIsRunning ?? false
        appsOnly?.stop()
        appsOnly = nil
        guard let model, let windowController, let window = windowController.window,
            StopPolicy.keepsWindow(
                isTerminating: isTerminating || endsWorker, windowIsVisible: window.isVisible && !window.isMiniaturized,
                traits: model.traits, machineIsRunning: isRunning)
        else {
            runner = nil
            endWorker()
            return
        }
        await runner?.show(agentPointer: nil)
        allDisplays?.stop()
        allDisplays = nil
        apply(displayWindows.machineStopped(), stopped: true)
        displayControllers = [:]
        toldPointerAccess = false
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
            endWorker()
        }
    }

    // The new worker opens its window in this one's place; a start from here passes the person on to it.
    private func handOver(to worker: Int32) {
        if let application = NSRunningApplication(processIdentifier: worker) {
            NSApp.yieldActivation(to: application)
            application.activate(from: .current)
        }
        endWorker()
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

    // The organization's keys, which the worker reads itself at each drag and drop of its window; a Debug worker
    // takes the profile osmatesd's TestManagedProfile names, in the daemon's defaults (ADR-0195).
    private static let policy: OrganizationPolicy = {
        #if DEBUG
            let test = UserDefaults(suiteName: "com.osmates.OSMates.Daemon")?.string(forKey: "TestManagedProfile")
            return OrganizationPolicy(source: ManagedPreferences(profile: test.map { URL(filePath: $0) }))
        #else
            return OrganizationPolicy(source: ManagedPreferences())
        #endif
    }()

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
                    String(localized: "The files could not be dropped in the guest."), Explanation(error).description)
            }
        }
    }

    private static func progress(_ text: String, _ fraction: Double?) -> String {
        fraction.map { "\(text): \(Int($0 * 100))%" } ?? text
    }

    private func takeDrag(at point: DisplayPoint, nudge: @escaping FileDragOut.Nudge) async -> [DraggedFile] {
        guard let runner else { return [] }
        do {
            return try await runner.dragOut(at: point, nudge: nudge)
        } catch {
            windowController?.alert(
                String(localized: "The files could not be dragged out of the guest."), Explanation(error).description)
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
                String(localized: "\(file.path) could not be copied from the guest."), Explanation(error).description)
            throw error
        }
    }

    // A window the person did not ask for, as one a CLI or agent start opens, waits for them (ADR-0074).
    private func present(_ view: NSView, input: any DisplayInput) {
        guard let model else { return }
        let systemShortcuts = SystemShortcuts(
            host: SymbolicHotKeys(), engine: model.traits.engine, system: model.traits.system)
        // Each window follows the Mac's displays; a Debug worker also takes a suite's feigned screen (ADR-0170).
        #if DEBUG
            let feigned = TestScreenSize(machine: model.spec.id)
            let screens: any HostScreenChanges = MergedScreenChanges([ScreenParameterChanges(), feigned])
            let feignedScreen: () -> DisplayWindowSizing.Size? = { feigned.size }
            let feignedPointScale: () -> Int? = { [machine = model.spec.id.description] in
                Self.testWindowScale(for: machine)
            }
        #else
            let screens: any HostScreenChanges = ScreenParameterChanges()
            let feignedScreen: () -> DisplayWindowSizing.Size? = { nil }
            let feignedPointScale: () -> Int? = { nil }
        #endif
        let oneDisplay = hostMacOS.flatMap { macOS in
            model.spec.hasDisplayPorts(on: macOS) ? nil : model.spec.oneDisplayReason(on: macOS)
        }
        let controller = MachineWindowController(
            model: model, showing: view, input: input, pasteboard: pasteboard, systemShortcuts: systemShortcuts,
            attended: attentionAsked, screens: screens, feignedScreen: feignedScreen,
            feignedPointScale: feignedPointScale, offersAllDisplays: hostMacOS != nil && oneDisplay == nil,
            offersAppsOnly: AppLaunchers.takes(model.spec))
        let logger = logger
        controller.displaySizer.readingChanged = { logger.notice("\($0, privacy: .public)") }
        controller.openLink = { link in Self.open(link) }
        makeAllDisplays(model: model, machine: controller, oneDisplay: hostMacOS == nil ? .noDisplay : oneDisplay)
        controller.openAccountSettings = { AppLinkOpener.open(AccountLink.settings.url, in: Self.app) }
        if let window = controller.window, let runner {
            let pointer = AgentPointerOverlay(parent: window)
            controller.agentPointer = pointer
            agentPointers.set(pointer, for: 0)
            Task { await runner.show(agentPointer: agentPointers) }
        }
        windowController = controller
        controller.showsForLease = opensWindow
        if opensWindow || attentionAsked {
            controller.show(activating: attentionAsked && NSApp.isActive)
        }
    }

    // The Mac's screens, which a Debug worker's TestScreens and TestSeparateSpaces feign for one machine (ADR-0226).
    private func makeAllDisplays(
        model: MachineWindowModel, machine: MachineWindowController, oneDisplay: OneDisplayReason?
    ) {
        #if DEBUG
            let test = TestHostScreens(machine: model.spec.id)
            let screens: any HostScreens = test
        #else
            let screens: any HostScreens = SystemHostScreens()
        #endif
        let logger = logger
        let controller = AllDisplaysController(
            screens: screens, model: model, oneDisplay: oneDisplay,
            log: { logger.notice("\($0, privacy: .public)") })
        #if DEBUG
            controller.feignsScreens = { test.isFeigned }
        #endif
        controller.window = { [weak self, weak machine] display in
            guard display != 0 else {
                return machine.flatMap { machine in
                    machine.window.map { window in
                        AllDisplaysController.Window(
                            window: window, sizer: machine.displaySizer,
                            place: { [weak window] frame in window?.setFrame(frame, display: true) })
                    }
                }
            }
            guard let display = self?.displayControllers[display] else { return nil }
            return AllDisplaysController.Window(
                window: display.displayWindow, sizer: display.displaySizer,
                place: { [weak display] frame in display?.place(frame) })
        }
        controller.explainSeparateSpaces = { [weak machine] in machine?.explainSeparateSpaces() }
        controller.reopenWindows = { [weak self] displays in
            guard let self else { return }
            apply(displayWindows.personReopened(displays))
        }
        machine.allDisplays = controller
        allDisplays = controller
    }

    // A Windows machine on the engine shows its apps in Mac windows of their own on request (ADR-0249).
    private func makeAppsOnly(_ view: any HypervisorDisplayView, keys: @escaping @Sendable (KeyTransition) -> Void) {
        guard let model, let runner, let windowController, AppLaunchers.takes(model.spec) else { return }
        let logger = logger
        let controller = AppsOnlyController(
            runner: runner, model: model, machine: windowController, display: view, keys: keys,
            build: own.signature, catalog: launcherCatalog, pasteboard: pasteboard,
            log: { logger.notice("\($0, privacy: .public)") })
        controller.changed = { [weak windowController] in windowController?.window?.toolbar?.validateVisibleItems() }
        windowController.appsOnly = controller
        appsOnly = controller
    }

    // osmatesd's setSeamless, or with nil its state: a machine whose display has yet to show has none.
    private func appsOnlyRequested(_ on: Bool?, opening: String?) async -> SeamlessState {
        guard let appsOnly else {
            let name = model?.name ?? ""
            let reason =
                if let model, !AppLaunchers.takes(model.spec) {
                    AppLaunchersError.notOnThisMachine.description
                } else {
                    "\(name) shows no display yet."
                }
            return SeamlessState(machine: name, on: false, windows: 0, apps: 0, reason: on == true ? reason : nil)
        }
        guard let on else { return appsOnly.current }
        return await appsOnly.request(on, opening: opening)
    }

    // A launcher's session: the view's endpoint for its app (ADR-0249 point 13).
    private func appsOnlyEndpoint(_ app: String?, opened: Bool) throws -> SeamlessEndpoint {
        guard let appsOnly else {
            throw ServiceError.guestFeatureUnavailable("\(model?.name ?? "The machine") shows no display yet.")
        }
        return try appsOnly.endpoint(app: app, opened: opened)
    }

    // View > Show Apps Only or Show Desktop while an app window is key, and the Dock menu's Show Desktop.
    @objc func toggleAppsOnly(_ sender: Any?) {
        appsOnly?.toggle()
    }

    // Edit > Paste in one of the worker's own app windows, whose responder chain ends here.
    @objc func paste(_ sender: Any?) {
        appsOnly?.pasteInWorkerWindow()
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(toggleAppsOnly(_:)):
            menuItem.title = appsOnly?.title ?? MachineWindowWords.showAppsOnly
            return appsOnly?.isAvailable == true
        case #selector(paste(_:)):
            return appsOnly.map { $0.workerWindowIsKey && $0.canPaste } ?? false
        default:
            return true
        }
    }

    // Each opens once the guest sets it up while its port is connected (ADR-0188, ADR-0226).
    private func present(_ displays: [DisplayWindowSource]) {
        guard let windowController, let machineKeys else { return }
        displayWindows = DisplayWindowSet(count: (displays.map(\.index).max() ?? 0) + 1)
        for display in displays {
            let controller = DisplayWindowController(source: display, machine: windowController)
            controller.closed = { [weak self] index in
                guard let self else { return }
                apply(displayWindows.personClosed(index))
            }
            displayControllers[display.index] = controller
            let input = RoutedDisplayInput(
                displayView: display.focusView, keys: machineKeys, showsMacPointer: display.showsMacPointer)
            agentPointers.set(windowController.adopt(controller, input: input), for: display.index)
            hook(display.hooks, display: display.index, window: { [weak controller] in controller?.window })
            display.hooks.pointerRefused = { [weak self, weak controller] access in
                guard let self, let controller else { return }
                controller.pointerRefused(access, announces: !toldPointerAccess)
                toldPointerAccess = true
            }
            display.hooks.pointerAccessChanged = { [weak controller] access in
                controller?.pointerAccessChanged(access)
            }
            display.followConnection { [weak self] isConnected in
                guard let self else { return }
                apply(
                    isConnected
                        ? displayWindows.displayConnected(display.index)
                        : displayWindows.displayDisconnected(display.index))
            }
            display.follow { [weak self, weak controller] shown in
                guard let self, let controller else { return }
                controller.shows(shown)
                apply(displayWindows.displayShown(controller.index))
            }
        }
    }

    // A display's view continues a drag over the machine's other display windows, and takes the click that moves
    // between them (ADR-0226).
    private func hook(_ hooks: DisplayWindowHooks, display: Int, window: @escaping () -> NSWindow?) {
        hooks.siblingPoint = { [weak self] location in
            guard let targets = self?.windowController?.hitTargets,
                let origin = targets.first(where: { $0.display == display })
            else { return nil }
            let point = DisplayHitTest.point(at: location, leaving: origin, among: targets)
            return point.display == display ? nil : point
        }
        hooks.takesFirstClick = { [weak self] in
            self?.windowController?.anotherWindowIsKey(than: window()) ?? false
        }
        #if DEBUG
            if let machine = model?.spec.id {
                let log = TestCursorLog(machine: machine)
                hooks.cursorSet = { cursor, shape in log.note(cursor, shape: shape, display: display) }
            }
        #endif
    }

    // A stop closes the windows at once, as their displays go with the machine.
    private func apply(_ changes: [DisplayWindowSet.Change], stopped: Bool = false) {
        for change in changes {
            switch change {
            case .show(let index):
                displayControllers[index]?.show()
                allDisplays?.windowShown(index)
            case .hide(let index):
                displayControllers[index]?.hide(leavingFullScreen: !stopped)
                allDisplays?.windowHidden(index)
            }
        }
    }

    // The agent's pointer over the display each action names (ADR-0085, ADR-0226).
    private let agentPointers = AgentPointerOverlays()

    // The OSMates.app the worker sits in: links open there, never in another copy that registered the same scheme
    // (ADR-0079), and its defaults hold what a Quit does (ADR-0091).
    private static let app = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()

    private static func open(_ link: AppLink) {
        AppLinkOpener.open(link.url, in: app)
    }

    // The library's Show Window ends the apps-only view, whose machine window then shows.
    private func personAskedForTheWindow() {
        attentionAsked = true
        appsOnly?.leave()
        windowController?.personAskedForTheWindow()
    }

    // The library's Show Window passes activation to this worker, and a click on its Dock icon reopens it; either
    // brings back a window that was closed (ADR-0047). Activated otherwise, by a click, ⌘Tab or macOS, a window the
    // person has yet to come to says how to type in it, and the log names the app in use before (ADR-0074).
    func applicationDidBecomeActive(_ notification: Notification) {
        guard appsOnly?.isOn != true else { return }
        windowController?.show(activating: true)
        if windowController?.becameActive() == true {
            logger.notice(
                "became active without the person; before it: \(self.appBefore ?? "unknown", privacy: .public)")
        }
    }

    // While the apps show in windows of their own, activation brings them forward and the machine window stays hidden.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard appsOnly?.isOn != true else { return false }
        apply(displayWindows.personReopened())
        windowController?.personCame()
        windowController?.show(activating: true)
        return false
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        windowController?.dockMenu()
    }

    // The library's About panel without credits, under the display name: CFBundleName is OSMatesWorker.
    @objc func showAbout(_ sender: Any?) {
        AboutPanel.show(name: Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "OSMates")
    }

    // Help > OSMates Help: the guide, as the app's Help menu opens it.
    @objc func openGuide(_ sender: Any?) {
        NSWorkspace.shared.open(HelpLinks.guide)
    }

    // The menus the window fills as they open; a machine without a window still lists its actions, which then do
    // nothing.
    func menuNeedsUpdate(_ menu: NSMenu) {
        if let windowController {
            windowController.menuNeedsUpdate(menu)
        } else if menu.identifier == MainMenu.machineMenu {
            MainMenu.fillMachineMenu(menu, from: model?.commands, target: nil)
        }
    }

    // The person's Quit, from the menu, ⌘Q, the Dock or another process, is answered at once: the question or the
    // setting's action follows, and the worker ends itself once its machine ended. macOS's quit at a logout, restart or
    // shutdown never asks and is answered once the machine ended, or refused while its stop waits for Windows, which
    // cancels that logout (ADR-0060). osmatesd stops a machine through the worker's session instead (ADR-0064, ADR-0091).
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard runner != nil, !endsNow else { return .terminateNow }
        let event = QuitEvent.current()
        let origin: QuitOrigin = event?.isMacOS == true ? .macOS : .person
        logger.notice(
            "Asked to quit from \(Self.source(of: event), privacy: .public): \(event?.description ?? "no event", privacy: .public)"
        )
        switch QuitPolicy.arrival(origin, during: quitProgress) {
        case .planForPerson:
            quitProgress = .asking
            Task { await planPersonsQuit(event) }
            return .terminateCancel
        case .planForMacOS(let closesQuestion):
            if closesQuestion {
                closeQuestion()
            }
            return macOSsQuit()
        case .bringQuestionForward:
            let activating = event?.activates ?? true
            let window = windowController?.prepareForQuestion(activating: activating)
            attract(activating: activating, hasWindow: window != nil)
            question?.bringForward()
            return .terminateCancel
        case .cancel:
            return .terminateCancel
        }
    }

    // macOS's plan reads no refusal, so its reply is known at once.
    private func macOSsQuit() -> NSApplication.TerminateReply {
        isTerminating = true
        let way: QuitWay
        switch QuitPolicy.plan(model?.report, refusal: nil, choice: quitChoice, origin: .macOS) {
        case .now:
            endsNow = true
            return .terminateNow
        case .refuse:
            logger.notice(
                "macOS's quit is refused: the stop waits for Windows, and the worker quits once the guest is off")
            quitProgress = .idle
            if let model {
                Task { try? await model.quit(.shutDown) }
            }
            return .terminateCancel
        case .run(let planned): way = planned
        // macOS's quit never asks.
        case .ask: way = .suspendElseShutDown
        }
        logger.notice("macOS's quit runs \(String(describing: way), privacy: .public)")
        quitProgress = .macOSQuit
        Task {
            try? await model?.quit(way)
            endWorker()
        }
        return .terminateLater
    }

    private func refusePendingQuit() {
        guard quitProgress == .macOSQuit else { return }
        quitProgress = .idle
        logger.notice("macOS's quit is refused: the stop came to wait for Windows")
        NSApp.reply(toApplicationShouldTerminate: false)
    }

    // Every path that ends the worker: a reply while macOS's quit waits for one, its own terminate otherwise.
    private func endWorker() {
        endsNow = true
        failure?.close()
        failure = nil
        if quitProgress == .macOSQuit {
            quitProgress = .idle
            NSApp.reply(toApplicationShouldTerminate: true)
        } else if NSApp.modalWindow != nil {
            // Once the modal loop ends, as a closed alert's does.
            RunLoop.main.perform(inModes: [.default]) { MainActor.assumeIsolated { NSApp.terminate(nil) } }
        } else {
            NSApp.terminate(nil)
        }
    }

    private var quitPreference: QuitPreference? {
        Bundle(url: Self.app)?.bundleIdentifier.map(QuitPreference.init(suite:))
    }

    private var quitChoice: QuitChoice {
        quitPreference?.choice ?? .ask
    }

    private func planPersonsQuit(_ event: QuitEvent?) async {
        guard let model else { return endWorker() }
        let plan = await model.quitPlan(choice: quitChoice)
        guard quitProgress == .asking else { return }
        switch plan {
        case .now:
            endWorker()
        case .refuse:
            quitProgress = .idle
        case .ask(let question):
            ask(question, of: model, for: event)
        case .run(let way):
            logger.notice("The quit runs \(String(describing: way), privacy: .public) without asking, as Settings say")
            act(way, for: event)
        }
    }

    // A quit from the menu or the Dock activates the worker; another process's never takes the focus. A sheet in an
    // inactive worker bounces the Dock icon once. AppKit itself bounces it for an inactive app's modal alert until the
    // worker is activated, and leaves that alert behind the active app.
    private func attract(activating: Bool, hasWindow: Bool) {
        if activating {
            NSApp.activate()
        }
        if hasWindow, !NSApp.isActive {
            NSApp.requestUserAttention(.informationalRequest)
        }
    }

    private func ask(_ question: QuitQuestion, of model: MachineWindowModel, for event: QuitEvent?) {
        let activating = event?.activates ?? true
        let window = windowController?.prepareForQuestion(activating: activating)
        attract(activating: activating, hasWindow: window != nil)
        let alert = QuitQuestionAlert(
            question, machine: model.name, memory: model.spec.memorySize, traits: model.traits,
            hasWindow: window != nil)
        self.question = alert
        let asks =
            switch question {
            case .suspendOrShutDown: "Asks whether to suspend or shut down"
            case .shutDown(let refusal, let cutsPower):
                "Asks whether to shut down\(cutsPower ? ", which cuts its power" : ""): \(refusal)"
            }
        logger.notice(
            "\(asks, privacy: .public), in \(window == nil ? "an alert" : "a sheet", privacy: .public), for a quit from \(Self.source(of: event), privacy: .public)"
        )
        alert.begin(on: window) { [weak self] way, remembers in
            self?.answered(way, remembers: remembers, for: event)
        }
    }

    private func answered(_ way: QuitWay?, remembers: Bool, for event: QuitEvent?) {
        question = nil
        guard quitProgress == .asking else { return }
        guard let way else {
            quitProgress = .idle
            logger.notice("The quit was cancelled")
            return
        }
        act(way, remembering: remembers ? quitPreference : nil, for: event)
    }

    // The worker ends once the machine ended, and a choice the person asked to keep is kept only then. A suspend the
    // person chose that fails keeps the machine, running or paused as it was, and says why; while macOS's quit waits,
    // that quit shuts the machine down instead.
    private func act(_ way: QuitWay, remembering preference: QuitPreference? = nil, for event: QuitEvent?) {
        guard let model else { return }
        quitProgress = .acting
        isTerminating = true
        Task {
            do {
                try await model.quit(way, remembering: preference)
                endWorker()
            } catch {
                guard quitProgress == .acting else { return }
                quitProgress = .idle
                isTerminating = false
                logger.notice(
                    "The quit's suspend failed, so the machine stays: \(String(describing: error), privacy: .public)")
                tell(error, of: model, for: event)
            }
        }
    }

    private func tell(_ error: any Error, of model: MachineWindowModel, for event: QuitEvent?) {
        let activating = event?.activates ?? true
        let window = windowController?.prepareForQuestion(activating: activating)
        attract(activating: activating, hasWindow: window != nil)
        let alert = QuitQuestionAlert(
            failure: MachineText.suspendFailed(machine: model.name), Explanation(error).description)
        failure = alert
        alert.begin(on: window) { [weak self] _, _ in self?.failure = nil }
    }

    private func closeQuestion() {
        question?.close()
        question = nil
        if quitProgress == .asking {
            quitProgress = .idle
        }
    }

    private static func source(of event: QuitEvent?) -> String {
        guard let event else { return "the menu or ⌘Q" }
        if event.isMacOS { return "macOS" }
        return event.sender == .dock ? "the Dock" : "another process"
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
    // The notices of several sources, in the order they come.
    nonisolated struct MergedHostSleep: HostSleep {
        let events: AsyncStream<HostSleepEvent>

        init(_ sources: [any HostSleep]) {
            let (events, continuation) = AsyncStream.makeStream(of: HostSleepEvent.self)
            self.events = events
            let readers = sources.map { source in
                Task {
                    for await event in source.events {
                        continuation.yield(event)
                    }
                }
            }
            continuation.onTermination = { _ in
                for reader in readers {
                    reader.cancel()
                }
            }
        }
    }

    // The Mac's sleep that a suite feigns for one machine with `defaults write com.osmates.OSMates.Worker TestHostSleep
    // -dict-add <machine id> asleep`, and ends with `awake`, observed while the worker runs (ADR-0109): a change only, so
    // that a value left from an earlier run does nothing. The suite reads the answer from the worker's log.
    nonisolated private final class TestHostSleep: NSObject, HostSleep, Sendable {
        let events: AsyncStream<HostSleepEvent>
        private let continuation: AsyncStream<HostSleepEvent>.Continuation
        private let machine: String
        private let last = Mutex<String?>(nil)
        nonisolated(unsafe) private var observation: NSKeyValueObservation?

        init(machine: VirtualMachineID) {
            self.machine = machine.description
            (events, continuation) = AsyncStream.makeStream(of: HostSleepEvent.self)
            super.init()
            last.withLock { $0 = Self.value(for: self.machine) }
            observation = UserDefaults.standard.observe(\.testHostSleep) { [weak self] _, _ in self?.read() }
        }

        private static func value(for machine: String) -> String? {
            UserDefaults.standard.dictionary(forKey: "TestHostSleep")?[machine] as? String
        }

        private func read() {
            let value = Self.value(for: machine)
            let changed = last.withLock { last in
                defer { last = value }
                return last != value
            }
            guard changed else { return }
            switch value {
            case "asleep": continuation.yield(.willSleep {})
            case "awake": continuation.yield(.awake)
            default: break
            }
        }
    }

    extension UserDefaults {
        @objc(TestHostSleep) nonisolated dynamic fileprivate var testHostSleep: [String: Any]? {
            dictionary(forKey: "TestHostSleep")
        }
    }

    // The changes of several sources, in the order they come.
    nonisolated struct MergedScreenChanges: HostScreenChanges {
        let changes: AsyncStream<Void>

        init(_ sources: [any HostScreenChanges]) {
            let (changes, continuation) = AsyncStream.makeStream(of: Void.self)
            self.changes = changes
            let readers = sources.map { source in
                Task {
                    for await change in source.changes {
                        continuation.yield(change)
                    }
                }
            }
            continuation.onTermination = { _ in
                for reader in readers {
                    reader.cancel()
                }
            }
        }
    }

    // Each guest cursor shape a display's view puts on the Mac's pointer, which a suite asks for with `defaults write
    // com.osmates.OSMates.Worker TestCursorLog -dict-add <machine id> <file>`: a line each with the display, the
    // cursor's size and hot spot in points, the SHA-256 of the shape's pixels, and 100 ms later the size and hot spot of
    // the app's current cursor (ADR-0226).
    @MainActor
    private struct TestCursorLog {
        let machine: VirtualMachineID

        func note(_ cursor: NSCursor, shape: GuestCursorShape, display: Int) {
            guard let path = UserDefaults.standard.dictionary(forKey: "TestCursorLog")?[machine.description] as? String
            else { return }
            let pixels = (shape.image.dataProvider?.data as Data?) ?? Data()
            let digest = SHA256.hash(data: pixels).map { String(format: "%02x", $0) }.joined()
            let set =
                "display=\(display) size=\(Self.size(cursor.image.size)) hot=\(Self.point(cursor.hotSpot)) "
                + "pixels=\(shape.image.width)x\(shape.image.height) sha256=\(digest)"
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                let current = NSCursor.current
                let line = set + " current=\(Self.size(current.image.size)) currentHot=\(Self.point(current.hotSpot))\n"
                guard let data = line.data(using: .utf8) else { return }
                if let file = FileHandle(forWritingAtPath: path) {
                    file.seekToEndOfFile()
                    file.write(data)
                    try? file.close()
                } else {
                    FileManager.default.createFile(atPath: path, contents: data)
                }
            }
        }

        private static func size(_ size: NSSize) -> String {
            "\(Self.number(size.width))x\(Self.number(size.height))"
        }

        private static func point(_ point: NSPoint) -> String {
            "\(Self.number(point.x)),\(Self.number(point.y))"
        }

        private static func number(_ value: CGFloat) -> String {
            String(format: "%g", Double(value))
        }
    }

    // A screen that a suite feigns for one machine's window with `defaults write com.osmates.OSMates.Worker
    // TestScreenSize -dict-add <machine id> 800x600`, the visible area in points, and ends by deleting it (ADR-0170):
    // each change is a change of the Mac's displays, and the window takes the size as its screen's while it is set. A
    // value left from an earlier run does nothing until it changes.
    nonisolated private final class TestScreenSize: NSObject, HostScreenChanges, Sendable {
        let changes: AsyncStream<Void>
        private let continuation: AsyncStream<Void>.Continuation
        private let machine: String
        private let last = Mutex<String?>(nil)
        private let taken = Mutex<String?>(nil)
        nonisolated(unsafe) private var observation: NSKeyValueObservation?

        init(machine: VirtualMachineID) {
            self.machine = machine.description
            (changes, continuation) = AsyncStream.makeStream(of: Void.self)
            super.init()
            last.withLock { $0 = Self.value(for: self.machine) }
            observation = UserDefaults.standard.observe(\.testScreenSize) { [weak self] _, _ in self?.read() }
        }

        private static func value(for machine: String) -> String? {
            UserDefaults.standard.dictionary(forKey: "TestScreenSize")?[machine] as? String
        }

        var size: DisplayWindowSizing.Size? {
            let parts = taken.withLock { $0 }?.split(separator: "x").compactMap { Double($0) } ?? []
            guard parts.count == 2, parts.allSatisfy({ $0 > 0 }) else { return nil }
            return DisplayWindowSizing.Size(width: parts[0], height: parts[1])
        }

        private func read() {
            let value = Self.value(for: machine)
            let changed = last.withLock { last in
                defer { last = value }
                return last != value
            }
            if changed {
                taken.withLock { $0 = value }
                continuation.yield()
            }
        }
    }

    extension UserDefaults {
        @objc(TestScreenSize) nonisolated dynamic fileprivate var testScreenSize: [String: Any]? {
            dictionary(forKey: "TestScreenSize")
        }
    }

    // `defaults write com.osmates.OSMates.Worker TestWindowScale -dict-add <machine id> -int 1` (ADR-0245 point 6).
    extension WorkerAppDelegate {
        nonisolated fileprivate static func testWindowScale(for machine: String) -> Int? {
            let value = UserDefaults.standard.dictionary(forKey: "TestWindowScale")?[machine]
            return (value as? NSNumber)?.intValue ?? (value as? String).flatMap { Int($0) }
        }
    }

    // The Mac's screens that a check feigns for one machine with `defaults write com.osmates.OSMates.Worker TestScreens
    // -dict-add <machine id> "0,0,1512x982@2 1512,0,2560x1440@1"`, each `x,y,WxH@scale` in points with the menu bar
    // screen first, and ends by deleting it; and "Displays have separate Spaces" with `TestSeparateSpaces -dict-add
    // <machine id> -bool false`. Each change of TestScreens is a change of the Mac's screens; a value left from an earlier
    // run does nothing until it changes. The fake screens decide the ports, the sizes, the scales and the layout, and
    // the windows go full screen on the real screens (ADR-0226).
    nonisolated private final class TestHostScreens: NSObject, HostScreens, Sendable {
        let changes: AsyncStream<Void>
        private let system = SystemHostScreens()
        private let machine: String
        private let last = Mutex<String?>(nil)
        private let taken = Mutex<[MacScreen]?>(nil)
        nonisolated(unsafe) private var observation: NSKeyValueObservation?
        nonisolated(unsafe) private var reader: Task<Void, Never>?

        init(machine: VirtualMachineID) {
            self.machine = machine.description
            let (changes, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
            self.changes = changes
            super.init()
            last.withLock { $0 = Self.value(for: self.machine) }
            observation = UserDefaults.standard.observe(\.testScreens) { [weak self] _, _ in
                guard let self, read() else { return }
                continuation.yield()
            }
            reader = Task { [system] in
                for await change in system.changes {
                    continuation.yield(change)
                }
            }
        }

        deinit {
            reader?.cancel()
        }

        private static func value(for machine: String) -> String? {
            UserDefaults.standard.dictionary(forKey: "TestScreens")?[machine] as? String
        }

        var isFeigned: Bool {
            taken.withLock { $0 } != nil
        }

        @MainActor var screens: [MacScreen] {
            taken.withLock { $0 } ?? system.screens
        }

        @MainActor var haveSeparateSpaces: Bool {
            let value = UserDefaults.standard.dictionary(forKey: "TestSeparateSpaces")?[machine]
            return (value as? NSNumber)?.boolValue ?? (value as? String).map { $0 != "false" && $0 != "0" }
                ?? system.haveSeparateSpaces
        }

        // Whether the value changed.
        private func read() -> Bool {
            let value = Self.value(for: machine)
            let changed = last.withLock { last in
                defer { last = value }
                return last != value
            }
            if changed {
                taken.withLock { $0 = value.flatMap(MacScreen.parse(test:)) }
            }
            return changed
        }
    }

    extension UserDefaults {
        @objc(TestScreens) nonisolated dynamic fileprivate var testScreens: [String: Any]? {
            dictionary(forKey: "TestScreens")
        }
    }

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
