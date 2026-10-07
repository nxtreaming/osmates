import OSMatesApplication
import OSMatesDomain
import Synchronization

/// A `WorkerLauncher` that records launches and terminations and pretends workers run until told otherwise.
public final class FakeWorkerLauncher: WorkerLauncher {
    private struct State {
        var launched: [VirtualMachineID] = []
        var terminated: [Int32] = []
        var exited: Set<Int32> = []
        var failure: (any Error)?
    }

    private let state = Mutex(State())

    public init() {}

    public var launched: [VirtualMachineID] {
        state.withLock { $0.launched }
    }

    public var terminated: [Int32] {
        state.withLock { $0.terminated }
    }

    /// Makes every later `launch` throw `error`.
    public func fail(with error: any Error) {
        state.withLock { $0.failure = error }
    }

    /// Simulates a worker that exits on its own, for example after a crash.
    public func exit(_ worker: Int32) {
        _ = state.withLock { $0.exited.insert(worker) }
    }

    public func launch(_ id: VirtualMachineID) async throws {
        try state.withLock { state in
            if let failure = state.failure { throw failure }
            state.launched.append(id)
        }
    }

    public func terminate(_ worker: Int32) async {
        state.withLock { $0.terminated.append(worker) }
    }

    public func isRunning(_ worker: Int32) -> Bool {
        state.withLock { !$0.exited.contains(worker) }
    }
}
