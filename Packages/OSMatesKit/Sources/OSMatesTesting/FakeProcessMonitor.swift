import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// Processes by identifier, with when each started and its parent, which tests start, end and reuse.
public final class FakeProcessMonitor: ProcessMonitor {
    private struct Process {
        var startedAt: Date
        var parent: Int32?
    }

    public static let defaultStart = Date(timeIntervalSince1970: 1000)

    private let state = Mutex<
        (processes: [Int32: Process], watchers: [Int32: [@Sendable () -> Void]], watches: [Int32: Int])
    >(([:], [:], [:]))

    public init(running: Set<Int32> = []) {
        state.withLock { state in
            for process in running {
                state.processes[process] = Process(startedAt: Self.defaultStart)
            }
        }
    }

    // Starts a process, or another one with the identifier of one that ran before.
    public func run(_ processIdentifier: Int32, startedAt: Date = defaultStart, parent: Int32? = nil) {
        state.withLock { $0.processes[processIdentifier] = Process(startedAt: startedAt, parent: parent) }
    }

    public func owner(_ processIdentifier: Int32) -> MachineOwner? {
        state.withLock { $0.processes[processIdentifier] }.map {
            MachineOwner(processIdentifier: processIdentifier, startedAt: $0.startedAt)
        }
    }

    public func parent(of process: MachineOwner) -> MachineOwner? {
        guard owner(process.processIdentifier) == process,
            let parent = state.withLock({ $0.processes[process.processIdentifier]?.parent })
        else { return nil }
        return owner(parent)
    }

    public func watches(of processIdentifier: Int32) -> Int {
        state.withLock { $0.watches[processIdentifier] ?? 0 }
    }

    public func watch(_ owner: MachineOwner, exited: @escaping @Sendable () -> Void) {
        let running = state.withLock { state in
            state.watches[owner.processIdentifier, default: 0] += 1
            state.watchers[owner.processIdentifier, default: []].append(exited)
            return state.processes[owner.processIdentifier].map {
                MachineOwner(processIdentifier: owner.processIdentifier, startedAt: $0.startedAt) == owner
            } ?? false
        }
        if !running {
            exited()
        }
    }

    public func exit(_ processIdentifier: Int32) {
        let watchers = state.withLock { state in
            state.processes[processIdentifier] = nil
            return state.watchers.removeValue(forKey: processIdentifier) ?? []
        }
        for watcher in watchers {
            watcher()
        }
    }
}
