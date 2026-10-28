import Foundation
import OSMatesDomain

// What the recorder reads of machines, served by the supervisor (ADR-0101).
public protocol RecordingSource: Sendable {
    // A library machine by its identifier or name, stopped or not; nil for one that is not there.
    func recorded(_ machine: AuditMachine) async -> RecordedMachine?
    func lease(of machine: VirtualMachineID) async -> MachineLease?
    func screenshot(of id: VirtualMachineID) async throws -> Screenshot
    func displayState(of id: VirtualMachineID) async throws -> DisplayState
    func waitForDisplay(of id: VirtualMachineID, until condition: DisplayCondition, timeout: Duration) async throws
        -> DisplayWait
}
