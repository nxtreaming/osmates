import OSMatesDomain

// Starts and stops the worker processes that run virtual machines (ADR-0005).
public protocol WorkerLauncher: Sendable {
    // Returns the new worker's process identifier, which it checks in with.
    func launch(_ id: VirtualMachineID) async throws -> Int32
    // Quits a worker as the Dock does, which asks first once the worker has a machine (ADR-0091).
    func terminate(_ worker: Int32) async
    // Force Quit's SIGTERM, which the worker answers as a forced stop (ADR-0060); true when it reached a running
    // worker (ADR-0063).
    @discardableResult func forceTerminate(_ worker: Int32) async -> Bool
    func kill(_ worker: Int32) async
    func isRunning(_ worker: Int32) -> Bool
    // Returns once the worker has exited, at once when it has already; a cancel ends the wait.
    func exited(_ worker: Int32) async
}
