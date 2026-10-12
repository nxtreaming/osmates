import Foundation
import Synchronization

// Threads for blocking disk transfers, one woken per job through the semaphore (ADR-0046).
final class BlockIOThreads: Sendable {
    private struct State {
        var jobs: [@Sendable () -> Void] = []
        var next = 0
        // Jobs submitted and not finished.
        var pending = 0
        var threads = 0
        var isStopped = false
        var waitsForIdle = 0
    }

    private let state = Mutex(State())
    private let available = DispatchSemaphore(value: 0)
    private let idle = NSCondition()
    private let name: String
    private let count: Int

    // The threads start with the first job.
    init(name: String, count: Int) {
        self.name = name
        self.count = count
    }

    // False once the pool has stopped; the job then never runs.
    @discardableResult
    func submit(_ job: @escaping @Sendable () -> Void) -> Bool {
        let starts = state.withLock { state -> Bool? in
            guard !state.isStopped else { return nil }
            state.jobs.append(job)
            state.pending += 1
            defer { if state.threads == 0 { state.threads = count } }
            return state.threads == 0
        }
        guard let starts else { return false }
        if starts { startThreads() }
        available.signal()
        return true
    }

    // Returns once every job submitted so far has finished.
    func drain() {
        waitUntil { $0.pending == 0 }
    }

    // Runs what was submitted, then ends the threads; later jobs are refused.
    func stop() {
        drain()
        let threads = state.withLock { state in
            state.isStopped = true
            return state.threads
        }
        for _ in 0..<threads {
            available.signal()
        }
        waitUntil { $0.threads == 0 }
    }

    private func waitUntil(_ condition: (State) -> Bool) {
        state.withLock { $0.waitsForIdle += 1 }
        idle.withLock {
            while !state.withLock({ condition($0) }) {
                idle.wait()
            }
        }
        state.withLock { $0.waitsForIdle -= 1 }
    }

    private func wakeWaiters() {
        idle.withLock { idle.broadcast() }
    }

    private func startThreads() {
        for index in 0..<count {
            let thread = Thread { [self] in work() }
            thread.name = "\(name) I/O \(index)"
            thread.start()
        }
    }

    private func work() {
        while true {
            available.wait()
            let job = state.withLock { state -> (@Sendable () -> Void)? in
                guard state.next < state.jobs.count else { return nil }
                let job = state.jobs[state.next]
                state.next += 1
                if state.next == state.jobs.count || state.next >= 1024 {
                    state.jobs.removeFirst(state.next)
                    state.next = 0
                }
                return job
            }
            guard let job else { break }
            job()
            let wakes = state.withLock { state in
                state.pending -= 1
                return state.pending == 0 && state.waitsForIdle > 0
            }
            if wakes { wakeWaiters() }
        }
        state.withLock { $0.threads -= 1 }
        wakeWaiters()
    }
}
