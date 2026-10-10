import Foundation
import OSMatesDomain

public protocol VirtualMachineEngine: Sendable {
    func makeMachine(for spec: VirtualMachineSpec, sharedNetwork: NetworkLease?) async throws -> any RunningMachine
    // Installs macOS from the spec's restore image into its empty disk and auxiliary storage. `progress` receives the
    // fraction done.
    func installMacOS(for spec: VirtualMachineSpec, progress: @escaping @Sendable (Double) -> Void) async throws
}

// A machine lives until the process that built it exits.
public protocol RunningMachine: Sendable {
    // Finishes when the machine has stopped.
    var events: AsyncStream<MachineEvent> { get }
    var isRunning: Bool { get async }
    func start() async throws
    func restore(from savedState: URL) async throws
    func requestStop() async throws
    func stop() async throws
    // The guest sees its link drop and come back, and renews its address.
    func reconnectNetwork(to sharedNetwork: NetworkLease?) async throws
    func screenshot() async throws -> Screenshot
    func displayState() async throws -> DisplayState
    func waitForDisplay(_ condition: DisplayCondition, timeout: Duration) async throws -> DisplayWait
    // Actions arrive already validated against the display; pasting is the runner's.
    func perform(_ actions: [InputAction]) async throws
    // Pauses, saves memory if asked, flushes and clones the disks, then resumes (ADR-0013).
    func snapshot(into directory: URL, includingMemory: Bool) async throws
    // Throws while nothing in the guest answers yet, for example during boot.
    func connectGuestAgent() async throws -> GuestAgentConnection
}

public enum MachineEvent: Sendable, Equatable {
    case stopped
    case failed(String)
    case networkLost(String)
}
