import Foundation
import OSMatesDomain

// What a machine's watchdog reads of osmatesd's machines and asks of them (ADR-0158).
public protocol WatchdogTarget: Sendable {
    // A library machine as recorded, nil for one deleted or from a spec file.
    func machine(_ id: VirtualMachineID) async -> MachineConfiguration?
    // Nil while no worker runs it.
    func state(of id: VirtualMachineID) async -> VirtualMachineState?
    // How long osmatesd has held the run's guest, paused or for a snapshot, on the suspending clock; it only grows.
    func heldTime(of id: VirtualMachineID) async -> Duration
    // `vm stop`'s stop with a bound, then a start as the run had it; `accepted` runs once its checks let it go, before
    // the stop. False when another request took the machine.
    func restart(_ machine: MachineConfiguration, accepted: @escaping @Sendable () async -> Void) async throws -> Bool
    // The same stop, and the machine stays stopped.
    func stop(_ machine: MachineConfiguration) async throws
    func announce(_ kind: VirtualMachineEvent.Kind, for machine: MachineConfiguration) async
}
