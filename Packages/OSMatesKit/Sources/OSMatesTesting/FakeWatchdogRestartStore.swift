import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// The watchdog's restarts in memory, as an earlier osmatesd left them.
public final class FakeWatchdogRestartStore: WatchdogRestartStore, Sendable {
    private let state: Mutex<[VirtualMachineID: WatchdogRestarts]>

    public init(_ restarts: [VirtualMachineID: WatchdogRestarts] = [:]) {
        state = Mutex(restarts)
    }

    public var restarts: [VirtualMachineID: WatchdogRestarts] {
        state.withLock { $0 }
    }

    public func load() throws -> [VirtualMachineID: WatchdogRestarts] {
        state.withLock { $0 }
    }

    public func save(_ restarts: [VirtualMachineID: WatchdogRestarts]) throws {
        state.withLock { $0 = restarts }
    }
}
