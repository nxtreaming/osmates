import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// Records launches and terminations, and pretends workers run until told otherwise.
public final class FakeWorkerLauncher: WorkerLauncher {
    private struct State {
        var launched: [VirtualMachineID] = []
        var priorities: [TaskPriority] = []
        var launchedAt: [ContinuousClock.Instant] = []
        var terminated: [Int32] = []
        var forceTerminated: [Int32] = []
        var killed: [Int32] = []
        var outlastingForceQuit: Set<Int32> = []
        var exited: Set<Int32> = []
        var failure: (any Error)?
        var nextWorker: Int32 = FakeWorkerLauncher.firstWorker
        var exitWaits: [Int32: [UUID: CheckedContinuation<Void, Never>]] = [:]

        // The waits of a worker that has exited now.
        mutating func ended(_ worker: Int32) -> [CheckedContinuation<Void, Never>] {
            exited.insert(worker)
            return exitWaits.removeValue(forKey: worker).map { Array($0.values) } ?? []
        }
    }

    // The process identifier the first launch hands out.
    public static let firstWorker: Int32 = 9

    private let state = Mutex(State())
    private let launchCount = CountWatch()

    public init() {}

    public var launched: [VirtualMachineID] {
        state.withLock { $0.launched }
    }

    // Returns once `count` launches in all were asked for, as they come: false only when the test's time limit or its
    // cancel ended the wait.
    public func untilLaunches(_ count: Int) async -> Bool {
        await launchCount.until { $0 >= count }
    }

    public var terminated: [Int32] {
        state.withLock { $0.terminated }
    }

    // The priority of the task each launch ran in, as a start at login runs (ADR-0123 point 8).
    public var launchPriorities: [TaskPriority] {
        state.withLock { $0.priorities }
    }

    public var launchInstants: [ContinuousClock.Instant] {
        state.withLock { $0.launchedAt }
    }

    public var forceTerminated: [Int32] {
        state.withLock { $0.forceTerminated }
    }

    public var killed: [Int32] {
        state.withLock { $0.killed }
    }

    // The process identifier `launch` hands out, a running one even when a worker of it exited before.
    public var nextWorker: Int32 {
        get { state.withLock { $0.nextWorker } }
        set { state.withLock { $0.nextWorker = newValue } }
    }

    // Makes every later `launch` throw `error`.
    public func fail(with error: any Error) {
        state.withLock { $0.failure = error }
    }

    // A worker that exits on its own, as after a crash.
    public func exit(_ worker: Int32) {
        for wait in state.withLock({ $0.ended(worker) }) {
            wait.resume()
        }
    }

    // A worker that exits on its own after `delay`, as one that ends with a machine it could not stop (ADR-0078).
    public func exit(_ worker: Int32, after delay: Duration) {
        _ = state.withLock { $0.exited.remove(worker) }
        Task {
            try? await Task.sleep(for: delay)
            exit(worker)
        }
    }

    // How many waits for a worker's exit there are now.
    public var exitWaits: Int {
        state.withLock { $0.exitWaits.values.map(\.count).reduce(0, +) }
    }

    // A worker whose SIGTERM handler never returns, which only `kill` ends; others end at `forceTerminate`.
    public func outlastForceQuit(_ worker: Int32) {
        _ = state.withLock { $0.outlastingForceQuit.insert(worker) }
    }

    public func launch(_ id: VirtualMachineID) async throws -> Int32 {
        let priority = Task.currentPriority
        return try state.withLock { state in
            if let failure = state.failure { throw failure }
            state.launched.append(id)
            launchCount.set(state.launched.count)
            state.priorities.append(priority)
            state.launchedAt.append(.now)
            state.exited.remove(state.nextWorker)
            return state.nextWorker
        }
    }

    public func terminate(_ worker: Int32) async {
        state.withLock { $0.terminated.append(worker) }
    }

    @discardableResult
    public func forceTerminate(_ worker: Int32) async -> Bool {
        let (acted, waits) = state.withLock { state -> (Bool, [CheckedContinuation<Void, Never>]) in
            guard worker > 0, !state.exited.contains(worker) else { return (false, []) }
            state.forceTerminated.append(worker)
            return (true, state.outlastingForceQuit.contains(worker) ? [] : state.ended(worker))
        }
        for wait in waits {
            wait.resume()
        }
        return acted
    }

    public func kill(_ worker: Int32) async {
        let waits = state.withLock { state in
            state.killed.append(worker)
            return state.ended(worker)
        }
        for wait in waits {
            wait.resume()
        }
    }

    public func isRunning(_ worker: Int32) -> Bool {
        state.withLock { state in worker > 0 && !state.exited.contains(worker) }
    }

    public func exited(_ worker: Int32) async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let waits = state.withLock { state in
                    guard worker > 0, !state.exited.contains(worker), !Task.isCancelled else { return false }
                    state.exitWaits[worker, default: [:]][id] = continuation
                    return true
                }
                if !waits { continuation.resume() }
            }
        } onCancel: {
            state.withLock { $0.exitWaits[worker]?.removeValue(forKey: id) }?.resume()
        }
    }
}
