import Foundation
import OSMatesDomain

// The share watch's machines, through the supervisor (ADR-0168).
public struct SupervisorShareWatchTarget: ShareWatchTarget {
    private let supervisor: VirtualMachineSupervisor

    public init(supervisor: VirtualMachineSupervisor) {
        self.supervisor = supervisor
    }

    public func machine(_ id: VirtualMachineID) async -> WatchedMachine? {
        await supervisor.watchedMachine(id)
    }

    public func announce(_ kind: VirtualMachineEvent.Kind, for id: VirtualMachineID, name: String) async {
        await supervisor.announce(kind, for: id, name: name)
    }
}
