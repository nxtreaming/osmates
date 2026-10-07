import AppKit
import OSMatesApplication
import OSMatesPlatform
import OSMatesVirtualization
import OSMatesXPC
import os

/// Composition root of the worker: wires the XPC coordinator and the Virtualization engine into a
/// `VirtualMachineRunner`, and owns the app's lifetime.
final class WorkerAppDelegate: NSObject, NSApplicationDelegate {
    private let logger = Logger(subsystem: "com.osmates.OSMates", category: "worker")
    private var runner: VirtualMachineRunner?

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let id = WorkspaceWorkerLauncher.machine(fromArguments: ProcessInfo.processInfo.arguments) else {
            logger.fault("The worker was launched without \(WorkspaceWorkerLauncher.machineArgument, privacy: .public)")
            NSApp.terminate(nil)
            return
        }
        let coordinator: XPCWorkerCoordinator
        do {
            coordinator = XPCWorkerCoordinator(connection: try DaemonConnection())
        } catch {
            logger.fault("The worker cannot reach osmatesd: \(String(describing: error), privacy: .public)")
            NSApp.terminate(nil)
            return
        }

        let engine = VirtualizationEngine(bindNetwork: NetworkBinder(coordinator: coordinator).bind)
        let runner = VirtualMachineRunner(id: id, worker: getpid(), coordinator: coordinator, engine: engine)
        self.runner = runner
        Task {
            do {
                let assignment = try await runner.checkIn()
                DockPresence.show(for: assignment.spec)
                await runner.run(assignment)
            } catch {
                logger.error("Check-in failed: \(String(describing: error), privacy: .public)")
            }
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
