import Foundation
import OSMatesDomain

/// Runs virtual machines with one virtualization technology, such as Apple's Virtualization framework.
public protocol VirtualMachineEngine: Sendable {
    /// Builds a machine from its spec. `sharedNetwork` is the lease from `MachineAssignment` when the
    /// machine joins a supervisor-owned network.
    func makeMachine(for spec: VirtualMachineSpec, sharedNetwork: NetworkLease?) async throws -> any RunningMachine
}

/// A machine built by an engine. It exists until the process that built it exits.
public protocol RunningMachine: Sendable {
    /// Events after `start()` succeeds. The stream finishes when the machine has stopped.
    var events: AsyncStream<MachineEvent> { get }
    var isRunning: Bool { get async }
    func start() async throws
    /// Starts the machine from memory a snapshot saved, instead of booting it.
    func restore(from savedState: URL) async throws
    /// Asks the guest to shut down, like pressing the power button.
    func requestStop() async throws
    /// Stops the machine at once, like pulling the power cord.
    func stop() async throws
    /// Moves the machine's network device to `sharedNetwork` after the network it was on ended. The guest sees
    /// its link go down and come back up, and renews its address as it would after a cable was unplugged.
    func reconnectNetwork(to sharedNetwork: NetworkLease?) async throws
    /// Captures the machine's display. Throws when the machine has none.
    func screenshot() async throws -> Screenshot
    /// Delivers keyboard and pointer actions to the guest, in order. The actions have been validated against the
    /// machine's display.
    func perform(_ actions: [InputAction]) async throws
    /// Takes a snapshot into `directory` without stopping the machine (ADR-0013): it pauses the machine, saves its
    /// memory when asked, flushes its writable disks and EFI variable store and clones them, then resumes it.
    func snapshot(into directory: URL, includingMemory: Bool) async throws
}

public enum MachineEvent: Sendable, Equatable {
    /// The guest shut down.
    case stopped
    /// The machine stopped because of an error.
    case failed(String)
    /// A network device lost its connection while the machine kept running.
    case networkLost(String)
}
