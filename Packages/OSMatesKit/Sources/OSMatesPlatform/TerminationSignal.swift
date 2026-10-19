import Darwin
import Dispatch
import Synchronization

// SIGTERM's default action would end the vCPUs with the process, before the disks are written (ADR-0060).
public final class TerminationSignal {
    private let source: any DispatchSourceSignal

    public init(
        _ number: Int32 = SIGTERM, bound: Duration, terminate: @escaping @Sendable () async -> Void,
        exit: @escaping @Sendable (Int32) -> Void = TerminationSignal.exit
    ) {
        signal(number, SIG_IGN)
        let queue = DispatchQueue(label: "com.osmates.OSMates.termination")
        source = DispatchSource.makeSignalSource(signal: number, queue: queue)
        let (handling, exiting) = (Once(), Once())
        let exitOnce: @Sendable (Int32) -> Void = { code in
            if exiting.isFirst() {
                exit(code)
            }
        }
        let (seconds, attoseconds) = bound.components
        let boundSeconds = Double(seconds) + Double(attoseconds) / 1e18
        source.setEventHandler { @Sendable in
            guard handling.isFirst() else { return }
            queue.asyncAfter(deadline: .now() + boundSeconds) { exitOnce(EXIT_FAILURE) }
            Task {
                await terminate()
                queue.async { exitOnce(EXIT_SUCCESS) }
            }
        }
        source.resume()
    }

    deinit {
        source.cancel()
    }

    // Past its bound a worker may hold the locks that atexit handlers take.
    public static let exit: @Sendable (Int32) -> Void = { code in
        if code == EXIT_SUCCESS {
            Darwin.exit(code)
        }
        _exit(code)
    }
}

private final class Once: Sendable {
    private let done = Mutex(false)

    func isFirst() -> Bool {
        done.withLock { done in
            defer { done = true }
            return !done
        }
    }
}
