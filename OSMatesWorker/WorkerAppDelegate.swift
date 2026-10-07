import AppKit
import OSMatesApplication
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
        let virtualization = VirtualizationEngine(
            bindNetwork: NetworkBinder(coordinator: coordinator).bind,
            presentDisplay: { [weak self] view, spec in
                let window = MachineWindow(showing: view, for: spec)
                window.show()
                self?.machineWindow = window
            },
            guestAgent: VirtualizationEngine.GuestAgentEndpoint(port: GuestAgentClient.port) { connection in
                try await GuestAgentClient.connect(over: connection)
            },
            // The worker runs from OSMates.app/Contents/Helpers.
            macGuestTools: Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
                .appending(path: "Resources/MacGuestTools", directoryHint: .isDirectory)
        )
        let engine = EngineRouter([.virtualization: virtualization, .hypervisor: HypervisorEngine()])
        let runner = VirtualMachineRunner(id: id, worker: getpid(), coordinator: coordinator, engine: engine)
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
