import AppKit
import Darwin
import OSMatesApplication
import OSMatesDomain

// A new instance of the worker app for each machine (ADR-0005).
public struct WorkspaceWorkerLauncher: WorkerLauncher {
    // `--machine <identifier>` tells a worker which machine to run.
    public static let machineArgument = "--machine"

    private let workerApplication: URL

    public init(workerApplication: URL) {
        self.workerApplication = workerApplication
    }

    public func launch(_ id: VirtualMachineID) async throws {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.activates = false
        configuration.addsToRecentItems = false
        configuration.arguments = [Self.machineArgument, id.description]
        _ = try await NSWorkspace.shared.openApplication(at: workerApplication, configuration: configuration)
    }

    public func terminate(_ worker: Int32) async {
        await MainActor.run {
            _ = NSRunningApplication(processIdentifier: worker)?.terminate()
        }
    }

    public func forceTerminate(_ worker: Int32) async {
        await MainActor.run { _ = runningWorker(worker)?.forceTerminate() }
    }

    public func kill(_ worker: Int32) async {
        guard await MainActor.run(body: { runningWorker(worker) != nil }) else { return }
        _ = Darwin.kill(worker, SIGKILL)
    }

    // Nil for a process identifier the system has since given another app.
    @MainActor private func runningWorker(_ worker: Int32) -> NSRunningApplication? {
        guard let application = NSRunningApplication(processIdentifier: worker),
            application.bundleIdentifier == Bundle(url: workerApplication)?.bundleIdentifier
        else { return nil }
        return application
    }

    public func isRunning(_ worker: Int32) -> Bool {
        Darwin.kill(worker, 0) == 0 || errno == EPERM
    }

    public static func machine(fromArguments arguments: [String]) -> VirtualMachineID? {
        guard let index = arguments.firstIndex(of: machineArgument), arguments.indices.contains(index + 1) else {
            return nil
        }
        return VirtualMachineID(arguments[index + 1])
    }
}
