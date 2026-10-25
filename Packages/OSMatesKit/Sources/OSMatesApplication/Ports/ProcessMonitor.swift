import Foundation
import OSMatesDomain

// Host processes that own machines (ADR-0033), and those that run agents' sessions (ADR-0077).
public protocol ProcessMonitor: Sendable {
    // The running process with this identifier, or nil when there is none.
    func owner(_ processIdentifier: Int32) -> MachineOwner?
    // Calls `exited` once the process ends, at once when it already has or is another process by now.
    func watch(_ owner: MachineOwner, exited: @escaping @Sendable () -> Void)
    // The process that started it, while both run; nil for launchd's children and once either is gone.
    func parent(of process: MachineOwner) -> MachineOwner?
}
