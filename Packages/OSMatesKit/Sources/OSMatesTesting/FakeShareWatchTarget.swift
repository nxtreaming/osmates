import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// Machines that run with their shares, and the events the share watch announced, in order.
public final class FakeShareWatchTarget: ShareWatchTarget, Sendable {
    private struct State {
        var machines: [VirtualMachineID: WatchedMachine] = [:]
        var announced: [(VirtualMachineID, VirtualMachineEvent.Kind)] = []
    }

    private let state = Mutex(State())
    private let reportCounts = Mutex<[VirtualMachineID: CountWatch]>([:])

    public init() {}

    private func reportCount(of id: VirtualMachineID) -> CountWatch {
        reportCounts.withLock { counts in
            if let count = counts[id] { return count }
            let count = CountWatch()
            counts[id] = count
            return count
        }
    }

    // Returns once the watch reported changed return paths of the machine `count` times, as the reports come: false
    // only when the test's time limit or its cancel ended the wait.
    public func untilReports(of id: VirtualMachineID, count: Int) async -> Bool {
        await reportCount(of: id).until { $0 >= count }
    }

    // Nil: the machine does not run.
    public func set(_ machine: WatchedMachine?, for id: VirtualMachineID) {
        state.withLock { $0.machines[id] = machine }
    }

    public func announced(of id: VirtualMachineID) -> [VirtualMachineEvent.Kind] {
        state.withLock { $0.announced.filter { $0.0 == id }.map(\.1) }
    }

    public func reports(of id: VirtualMachineID) -> [ReturnPathReport] {
        announced(of: id).compactMap {
            if case .returnPathsChanged(let report) = $0 { report } else { nil }
        }
    }

    public func machine(_ id: VirtualMachineID) async -> WatchedMachine? {
        state.withLock { $0.machines[id] }
    }

    public func announce(_ kind: VirtualMachineEvent.Kind, for id: VirtualMachineID, name: String) async {
        state.withLock { state in
            state.announced.append((id, kind))
            if case .returnPathsChanged = kind {
                reportCount(of: id).add()
            }
        }
    }
}

public final class FakeShareWatchStore: ShareWatchStore, Sendable {
    private let baselines = Mutex<[VirtualMachineID: ShareBaseline]>([:])

    public init() {}

    public var stored: [VirtualMachineID: ShareBaseline] {
        baselines.withLock { $0 }
    }

    public func machines() throws -> [VirtualMachineID] {
        baselines.withLock { Array($0.keys) }
    }

    public func load(_ id: VirtualMachineID) throws -> ShareBaseline? {
        baselines.withLock { $0[id] }
    }

    public func save(_ baseline: ShareBaseline, of id: VirtualMachineID) throws {
        baselines.withLock { $0[id] = baseline }
    }

    public func remove(_ id: VirtualMachineID) throws {
        _ = baselines.withLock { $0.removeValue(forKey: id) }
    }
}
