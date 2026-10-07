import Foundation
import OSMatesDomain

/// What the supervisor asks of the worker that runs a machine: its screen and its keyboard and pointer.
///
/// `VirtualMachineRunner` implements it inside the worker; the supervisor reaches it through an XPC adapter.
public protocol MachineControl: Sendable {
    func screenshot() async throws -> Screenshot
    /// Performs the actions in order. Points are guest pixels on the machine's display.
    func perform(_ actions: [InputAction]) async throws
    /// Snapshots the running machine into `directory` (ADR-0013).
    func snapshot(into directory: URL, includingMemory: Bool) async throws
}
