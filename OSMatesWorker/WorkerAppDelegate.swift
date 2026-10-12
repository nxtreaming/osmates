import AppKit
import OSMatesApplication
import OSMatesDomain
import OSMatesFUSE
import OSMatesGuestAgent
import OSMatesHypervisor
import OSMatesPlatform
import OSMatesVirtualization
import OSMatesXPC
import os

final class WorkerAppDelegate: NSObject, NSApplicationDelegate {
    private let logger = Logger(subsystem: "com.osmates.OSMates", category: "worker")
    private var runner: VirtualMachineRunner?
    private var machineWindow: MachineWindow?
    private let pasteboard = SystemPasteboard()
    private var clipboardStatus: ClipboardStatus?
    private var copiesOut = 0

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let id = WorkspaceWorkerLauncher.machine(fromArguments: ProcessInfo.processInfo.arguments) else {
            logger.fault("The worker was launched without \(WorkspaceWorkerLauncher.machineArgument, privacy: .public)")
            NSApp.terminate(nil)
            return
        }
        let coordinator = XPCWorkerCoordinator(connection: DaemonConnection())
        let presentDisplay: VirtualizationEngine.DisplayPresenter = { [weak self] view, spec in
            self?.present(view, for: spec, sizing: nil)
        }
        let presentSizedDisplay: HypervisorEngine.DisplayPresenter = { [weak self] view, spec, sizing in
            self?.present(view, for: spec, sizing: sizing)
        }
        // The worker runs from OSMates.app/Contents/Helpers.
        let resources = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Resources", directoryHint: .isDirectory)
        let virtualization = VirtualizationEngine(
            bindNetwork: NetworkBinder(coordinator: coordinator).bind,
            presentDisplay: presentDisplay,
            guestAgent: VirtualizationEngine.GuestAgentEndpoint(port: GuestAgentChannel.port) { connection in
                try await GuestAgentClient.connect(over: connection)
            },
            macGuestTools: resources.appending(path: "MacGuestTools", directoryHint: .isDirectory)
        )
        raiseOpenFileLimit()
        let engine = EngineRouter([
            .virtualization: virtualization,
            .hypervisor: HypervisorEngine(
                presentDisplay: presentSizedDisplay, bindNetwork: NetworkBinder(coordinator: coordinator).link,
                connectGuestAgent: { connection, frozenTime in
                    try await GuestAgentClient.connect(over: connection, frozenTime: frozenTime)
                },
                makeFileServer: Self.makeFileServer,
                dropFiles: { [weak self] files, point in self?.drop(files, at: point) },
                dragOut: HypervisorEngine.DragOut(
                    take: { [weak self] point in await self?.takeDrag(at: point) ?? [] },
                    copy: { [weak self] file, url in try await self?.copyDragged(file, to: url) })),
        ])
        let guestAgents = Result { try GuestAgentPackages.load(from: resources) }.mapError { error in
            ServiceError.guestAgentUnavailable("The app's guest agents cannot be read: \(error)")
        }
        if case .failure(let error) = guestAgents {
            logger.error("\(String(describing: error), privacy: .public)")
        }
        let logger = logger
        let clipboard = ClipboardHost(
            pasteboard: pasteboard, files: HostFiles(),
            folder: FileManager.default.temporaryDirectory.appending(path: "OSMates Clipboard/\(id)").path)
        let status = StatusCoordinator(coordinator: coordinator) { [weak self] in self?.machineWindow?.showStatus($0) }
        let runner = VirtualMachineRunner(
            id: id, worker: getpid(), coordinator: status, engine: engine, guestAgents: guestAgents,
            workerLog: { try ProcessLog.entries() }, log: { logger.notice("\($0, privacy: .public)") },
            clipboardHost: clipboard)
        self.runner = runner
        Task {
            for await status in await runner.clipboardUpdates() {
                clipboardStatus = status
                machineWindow?.show(status)
                DockPresence.badge(for: status)
            }
        }

        // When osmatesd exits, the machine keeps running and rejoins the supervisor that launchd starts next.
        Task {
            for await _ in coordinator.interruptions {
                logger.notice("Lost the connection to osmatesd; rejoining")
                await runner.rejoin()
            }
        }
        Task {
            do {
                let assignment = try await runner.checkIn()
                DockPresence.show(for: assignment.spec)
                NSApp.mainMenu = MainMenu.make(for: assignment.spec)
                await runner.run(assignment)
            } catch {
                logger.error("Check-in failed: \(String(describing: error), privacy: .public)")
            }
            // The machine has stopped. Terminating later from here would wait on this task's own actor.
            self.runner = nil
            NSApp.terminate(nil)
        }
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
            setShares: { shares, protected in server.setShares(shares, outside: protected) })
    }

    private func drop(_ files: [URL], at point: DisplayPoint) {
        guard let runner else { return }
        let paths = files.map { $0.path(percentEncoded: false) }
        machineWindow?.showDrop("Dropping \(files.count == 1 ? "1 item" : "\(files.count) items") in the guest")
        Task { [weak self] in
            do {
                let effect = try await runner.drop(paths, at: point) { [weak self] fraction in
                    await self?.machineWindow?.showDrop(
                        "Copying to the guest" + (fraction.map { String(format: ": %.0f%%", $0 * 100) } ?? ""))
                }
                self?.machineWindow?.showDrop(effect == .none ? "Nothing in the guest took the dropped files" : nil)
            } catch {
                self?.machineWindow?.showDrop(nil)
                self?.machineWindow?.alert("The files could not be dropped in the guest.", String(describing: error))
            }
        }
    }

    private func takeDrag(at point: DisplayPoint) async -> [DraggedFile] {
        guard let runner else { return [] }
        do {
            return try await runner.dragOut(at: point)
        } catch {
            machineWindow?.alert("The files could not be dragged out of the guest.", String(describing: error))
            return []
        }
    }

    // The person may drop several files at once, which copy together.
    private func copyDragged(_ file: GuestDraggedFile, to url: URL) async throws {
        guard let runner else { throw CocoaError(.fileWriteUnknown) }
        copiesOut += 1
        machineWindow?.showDrop("Copying from the guest")
        defer {
            copiesOut -= 1
            if copiesOut == 0 {
                machineWindow?.showDrop(nil)
            }
        }
        do {
            try await runner.copyDragged(file, to: url.path(percentEncoded: false)) { [weak self] fraction in
                await self?.machineWindow?.showDrop(
                    "Copying from the guest" + (fraction.map { String(format: ": %.0f%%", $0 * 100) } ?? ""))
            }
        } catch {
            machineWindow?.alert("\(file.path) could not be copied from the guest.", String(describing: error))
            throw error
        }
    }

    private func present(_ view: NSView, for spec: VirtualMachineSpec, sizing: DisplayWindowSizing?) {
        let window = MachineWindow(
            showing: view, for: spec, sizing: sizing, clipboard: spec.guestSystem == .windows ? clipboard() : nil)
        if let clipboardStatus {
            window.show(clipboardStatus)
        }
        window.show(activating: false)
        machineWindow = window
    }

    // The library's Show Window passes activation to this worker, and a click on its Dock icon reopens it; either
    // brings back a window that was closed (ADR-0047).
    func applicationDidBecomeActive(_ notification: Notification) {
        machineWindow?.show(activating: true)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        machineWindow?.show(activating: true)
        return false
    }

    private func clipboard() -> MachineWindow.Clipboard? {
        guard let runner else { return nil }
        return MachineWindow.Clipboard(
            pasteboard: pasteboard,
            becameKey: { Task { await runner.windowBecameKey() } },
            resignedKey: { Task { await runner.windowResignedKey() } },
            paste: { read in Task { await runner.paste(await read.pasted()) } },
            choose: { sharing in
                Task {
                    do {
                        try await runner.requestClipboardSharing(sharing)
                    } catch {
                        let alert = NSAlert()
                        alert.messageText = "The clipboard setting did not change."
                        alert.informativeText = String(describing: error)
                        alert.runModal()
                    }
                }
            })
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let runner else { return .terminateNow }
        Task {
            await runner.shutDown()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
