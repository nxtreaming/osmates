import OSMatesDomain

// Starts and stops the worker processes that run virtual machines (ADR-0005).
public protocol WorkerLauncher: Sendable {
    // The worker checks in with its process identifier.
    func launch(_ id: VirtualMachineID) async throws
    // Asks a worker to shut its machine down and quit.
    func terminate(_ worker: Int32) async
    // SIGTERM, which the worker answers as a forced stop (ADR-0060).
    func forceTerminate(_ worker: Int32) async
    func kill(_ worker: Int32) async
    func isRunning(_ worker: Int32) -> Bool
}
