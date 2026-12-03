import Foundation
import OSMatesDomain

// Where osmatesd keeps each machine's watchdog restarts in the hour, so that its relaunch keeps the cap (ADR-0158).
public protocol WatchdogRestartStore: Sendable {
    // Empty when nothing was stored yet.
    func load() throws -> [VirtualMachineID: WatchdogRestarts]
    func save(_ restarts: [VirtualMachineID: WatchdogRestarts]) throws
}
