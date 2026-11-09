import Foundation

// One OS thread, as EGL binds a context to its thread; macOS has no eventfd, so it polls while fences wait.
final class RendererThread: Thread, @unchecked Sendable {
    // `condition` guards `jobs` and `isStopping`; `isWaiting` and `poll` are set before `start`.
    private let condition = NSCondition()
    private var jobs: [@Sendable () -> Void] = []
    private var isStopping = false
    private let pollInterval: TimeInterval
    var isWaiting: () -> Bool = { false }
    var poll: () -> Void = {}

    init(name: String, pollInterval: TimeInterval = 0.001) {
        self.pollInterval = pollInterval
        super.init()
        self.name = name
        // ANGLE compiles the guest's shaders on this thread.
        stackSize = 16 << 20
        qualityOfService = .userInitiated
    }

    func async(_ job: @escaping @Sendable () -> Void) {
        condition.withLock {
            jobs.append(job)
            condition.signal()
        }
    }

    // Never from this thread.
    func sync<T: Sendable>(_ job: @escaping @Sendable () -> T) -> T {
        let done = DispatchSemaphore(value: 0)
        let result = ResultBox<T>()
        async {
            result.value = job()
            done.signal()
        }
        done.wait()
        guard let value = result.value else { preconditionFailure("a renderer job returned nothing") }
        return value
    }

    // Ends the thread after the jobs already sent.
    func finish() {
        condition.withLock {
            isStopping = true
            condition.signal()
        }
    }

    override func main() {
        while true {
            condition.lock()
            if jobs.isEmpty, !isStopping {
                if isWaiting() {
                    _ = condition.wait(until: Date(timeIntervalSinceNow: pollInterval))
                } else {
                    condition.wait()
                }
            }
            let batch = jobs
            jobs.removeAll(keepingCapacity: true)
            let ends = isStopping && batch.isEmpty
            condition.unlock()
            if ends { return }
            autoreleasepool {
                for job in batch {
                    job()
                }
                if isWaiting() {
                    poll()
                }
            }
        }
    }
}

// A job's result, written on the renderer's thread before the semaphore it waits on is signalled.
private final class ResultBox<T>: @unchecked Sendable {
    var value: T?
}
