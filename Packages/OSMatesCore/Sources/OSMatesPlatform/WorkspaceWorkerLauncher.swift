import AppKit
import Darwin
import OSMatesApplication
import OSMatesDomain

// A new instance of the worker app for each machine (ADR-0005).
public struct WorkspaceWorkerLauncher: WorkerLauncher {
    // `--machine <identifier>` tells a worker which machine to run.
    public static let machineArgument = "--machine"

    private let workerApplication: URL
    // A process identifier may name another app by the time it is acted on.
    private let workerIdentifier: String?

    public init(workerApplication: URL) {
        self.workerApplication = workerApplication
        workerIdentifier = Bundle(url: workerApplication)?.bundleIdentifier
    }

    public func launch(_ id: VirtualMachineID) async throws -> Int32 {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.activates = false
        configuration.addsToRecentItems = false
        configuration.arguments = [Self.machineArgument, id.description]
        return try await NSWorkspace.shared.openApplication(at: workerApplication, configuration: configuration)
            .processIdentifier
    }

    public func terminate(_ worker: Int32) async {
        await MainActor.run {
            _ = self.application(worker)?.terminate()
        }
    }

    @discardableResult
    public func forceTerminate(_ worker: Int32) async -> Bool {
        await MainActor.run {
            self.application(worker)?.forceTerminate() ?? false
        }
    }

    public func kill(_ worker: Int32) async {
        guard await MainActor.run(body: { self.application(worker) != nil }) else { return }
        _ = Darwin.kill(worker, SIGKILL)
    }

    // kill(2) with pid 0 or below addresses process groups.
    public func isRunning(_ worker: Int32) -> Bool {
        worker > 0 && (Darwin.kill(worker, 0) == 0 || errno == EPERM)
    }

    // The kernel's exit event; a worker that exited before the source watched it sends none, so it is looked at once
    // the source runs.
    public func exited(_ worker: Int32) async {
        guard isRunning(worker) else { return }
        let source = DispatchSource.makeProcessSource(identifier: worker, eventMask: .exit, queue: Self.exits)
        let (exit, exited) = AsyncStream.makeStream(of: Void.self)
        source.setEventHandler { exited.finish() }
        source.activate()
        if !isRunning(worker) {
            exited.finish()
        }
        for await _ in exit {}
        source.cancel()
    }

    private static let exits = DispatchQueue(label: "com.osmates.daemon.worker-exits")

    @MainActor
    private func application(_ worker: Int32) -> NSRunningApplication? {
        guard worker > 0, let workerIdentifier, let application = NSRunningApplication(processIdentifier: worker),
            application.bundleIdentifier == workerIdentifier, !application.isTerminated
        else { return nil }
        return application
    }

    public static func machine(fromArguments arguments: [String]) -> VirtualMachineID? {
        guard let index = arguments.firstIndex(of: machineArgument), arguments.indices.contains(index + 1) else {
            return nil
        }
        return VirtualMachineID(arguments[index + 1])
    }
}
