import AppKit
import Darwin
import OSMatesApplication
import OSMatesDomain

/// `WorkerLauncher` that opens a new instance of the worker app for each machine (ADR-0005).
public struct WorkspaceWorkerLauncher: WorkerLauncher {
    /// The argument that tells a worker which machine to run: `--machine <identifier>`.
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

    public func isRunning(_ worker: Int32) -> Bool {
        kill(worker, 0) == 0 || errno == EPERM
    }

    /// The machine a worker was launched for, read from its arguments.
    public static func machine(fromArguments arguments: [String]) -> VirtualMachineID? {
        guard let index = arguments.firstIndex(of: machineArgument), arguments.indices.contains(index + 1) else {
            return nil
        }
        return VirtualMachineID(arguments[index + 1])
    }
}
