import Foundation
import OSMatesDomain

// The watchdog's machines, through the supervisor and the library (ADR-0158).
public struct SupervisorWatchdogTarget: WatchdogTarget {
    private let supervisor: VirtualMachineSupervisor
    private let library: MachineLibrary

    public init(supervisor: VirtualMachineSupervisor, library: MachineLibrary) {
        self.supervisor = supervisor
        self.library = library
    }

    public func machine(_ id: VirtualMachineID) async -> MachineConfiguration? {
        await library.machine(id: id)
    }

    public func state(of id: VirtualMachineID) async -> VirtualMachineState? {
        await supervisor.state(of: id)?.state
    }

    public func heldTime(of id: VirtualMachineID) async -> Duration {
        await supervisor.heldTime(of: id)
    }

    public func restart(_ machine: MachineConfiguration, accepted: @escaping @Sendable () async -> Void) async throws
        -> Bool
    {
        try await supervisor.restartForWatchdog(machine, accepted: accepted) != nil
    }

    public func stop(_ machine: MachineConfiguration) async throws {
        try await supervisor.stopForWatchdog(machine)
    }

    public func announce(_ kind: VirtualMachineEvent.Kind, for machine: MachineConfiguration) async {
        await supervisor.announce(kind, for: machine)
    }
}
