import AppKit
import OSMatesApplication
import OSMatesDomain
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

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let id = WorkspaceWorkerLauncher.machine(fromArguments: ProcessInfo.processInfo.arguments) else {
            logger.fault("The worker was launched without \(WorkspaceWorkerLauncher.machineArgument, privacy: .public)")
            NSApp.terminate(nil)
            return
        }
        let coordinator = XPCWorkerCoordinator(connection: DaemonConnection())
        let presentDisplay = { @MainActor [weak self] (view: NSView, spec: VirtualMachineSpec) in
            let window = MachineWindow(showing: view, for: spec)
            window.show()
            self?.machineWindow = window
        }
        let presentSizedDisplay = {
            @MainActor [weak self] (view: NSView, spec: VirtualMachineSpec, sizing: DisplayWindowSizing) in
            let window = MachineWindow(showing: view, for: spec, sizing: sizing)
            window.show()
            self?.machineWindow = window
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
        let engine = EngineRouter([
            .virtualization: virtualization,
            .hypervisor: HypervisorEngine(
                presentDisplay: presentSizedDisplay, bindNetwork: NetworkBinder(coordinator: coordinator).link,
                connectGuestAgent: { connection in try await GuestAgentClient.connect(over: connection) }),
        ])
        let guestAgents = Result { try GuestAgentPackages.load(from: resources) }.mapError { error in
            ServiceError.guestAgentUnavailable("The app's guest agents cannot be read: \(error)")
        }
        if case .failure(let error) = guestAgents {
            logger.error("\(String(describing: error), privacy: .public)")
        }
        let logger = logger
        let runner = VirtualMachineRunner(
            id: id, worker: getpid(), coordinator: coordinator, engine: engine, guestAgents: guestAgents,
            workerLog: { try ProcessLog.entries() }, log: { logger.notice("\($0, privacy: .public)") })
        self.runner = runner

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
                await runner.run(assignment)
            } catch {
                logger.error("Check-in failed: \(String(describing: error), privacy: .public)")
            }
            // The machine has stopped. Terminating later from here would wait on this task's own actor.
            self.runner = nil
            NSApp.terminate(nil)
        }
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
