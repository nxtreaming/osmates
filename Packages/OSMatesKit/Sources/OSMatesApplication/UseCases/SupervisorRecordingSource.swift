import Foundation
import OSMatesDomain

// A stopped library machine is recorded too; the screen is the one an agent gets (ADR-0101).
extension VirtualMachineSupervisor: RecordingSource {
    public func recorded(_ machine: AuditMachine) async -> RecordedMachine? {
        await libraryMachine(machine).map(RecordedMachine.init)
    }

    public func lease(of machine: VirtualMachineID) async -> MachineLease? {
        currentLease(of: machine)
    }
}
