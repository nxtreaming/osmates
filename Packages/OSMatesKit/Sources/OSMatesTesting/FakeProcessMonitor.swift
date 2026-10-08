import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

public final class FakeProcessMonitor: ProcessMonitor {
    private let state = Mutex<(running: Set<Int32>, watchers: [Int32: [@Sendable () -> Void]])>(([], [:]))

    public init(running: Set<Int32> = []) {
        state.withLock { $0.running = running }
    }

    public func owner(_ processIdentifier: Int32) -> MachineOwner? {
        state.withLock { $0.running.contains(processIdentifier) }
            ? MachineOwner(processIdentifier: processIdentifier, startedAt: Date(timeIntervalSince1970: 1000)) : nil
    }

    public func watch(_ owner: MachineOwner, exited: @escaping @Sendable () -> Void) {
        let running = state.withLock { state in
            state.watchers[owner.processIdentifier, default: []].append(exited)
            return state.running.contains(owner.processIdentifier)
        }
        if !running {
            exited()
        }
    }

    public func exit(_ processIdentifier: Int32) {
        let watchers = state.withLock { state in
            state.running.remove(processIdentifier)
            return state.watchers.removeValue(forKey: processIdentifier) ?? []
        }
        for watcher in watchers {
            watcher()
        }
    }
}
