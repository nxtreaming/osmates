import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// Locks by file in memory: a test sets a holder as another process, and an acquisition holds until its lease goes.
public final class FakeBundleLock: BundleLock {
    private struct State {
        var holders: [URL: WorkerLock] = [:]
        var acquisitions: [Acquisition] = []
        var unsupported = false
        var heldQuestions: [CheckedContinuation<Void, Never>]?
    }

    public struct Acquisition: Equatable, Sendable {
        public var file: URL
        public var holder: WorkerLock
    }

    private let state = Mutex(State())

    public init() {}

    public var acquisitions: [Acquisition] {
        state.withLock { $0.acquisitions }
    }

    // A process that holds `file`, or none.
    public func setHolder(_ holder: Int32?, at file: URL) {
        state.withLock { $0.holders[file] = holder.map { WorkerLock(pid: $0) } }
    }

    // A worker that names its build and machine, as one of another build does (ADR-0093).
    public func setHolder(_ holder: WorkerLock?, at file: URL) {
        state.withLock { $0.holders[file] = holder }
    }

    // As on a volume without advisory locks.
    public var isUnsupported: Bool {
        get { state.withLock { $0.unsupported } }
        set { state.withLock { $0.unsupported = newValue } }
    }

    public func acquire(at file: URL, holder: WorkerLock) async throws -> any BundleLease {
        try state.withLock { state in
            if state.unsupported { throw BundleLockError.unsupported(file) }
            if let held = state.holders[file] { throw BundleLockError.held(held) }
            state.holders[file] = holder
            state.acquisitions.append(Acquisition(file: file, holder: holder))
        }
        return Lease { [weak self] in self?.setHolder(Int32?.none, at: file) }
    }

    // Questions for a holder wait until released, as a reader does while a holder writes its pid.
    public func holdQuestions() {
        state.withLock { $0.heldQuestions = $0.heldQuestions ?? [] }
    }

    public func releaseQuestions() {
        let waiting = state.withLock { state in
            defer { state.heldQuestions = nil }
            return state.heldQuestions ?? []
        }
        for continuation in waiting {
            continuation.resume()
        }
    }

    public var questionsHeld: Int {
        state.withLock { $0.heldQuestions?.count ?? 0 }
    }

    public func holder(at file: URL) async -> WorkerLock? {
        await withCheckedContinuation { continuation in
            let waits = state.withLock { state in
                state.heldQuestions?.append(continuation)
                return state.heldQuestions != nil
            }
            if !waits { continuation.resume() }
        }
        return state.withLock { $0.holders[file] }
    }

    private final class Lease: BundleLease {
        private let release: @Sendable () -> Void

        init(release: @escaping @Sendable () -> Void) {
            self.release = release
        }

        deinit {
            release()
        }
    }
}
