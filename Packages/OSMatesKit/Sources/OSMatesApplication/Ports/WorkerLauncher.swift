import OSMatesDomain

/// Starts and stops the worker processes that run virtual machines (ADR-0005).
public protocol WorkerLauncher: Sendable {
    /// Launches a new worker for the machine. The worker checks in with its process identifier.
    func launch(_ id: VirtualMachineID) async throws
    /// Asks a worker to shut its machine down and quit.
    func terminate(_ worker: Int32) async
    func isRunning(_ worker: Int32) -> Bool
}
