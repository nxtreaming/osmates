import Foundation
import Synchronization

// A child's pipe read to its end on its own thread; past `limit` bytes the rest is dropped.
public final class PipeDrain: Sendable {
    private let limit: Int
    private let state = Mutex<(data: Data?, waiters: [CheckedContinuation<Data, Never>])>((nil, []))

    public init(keeping limit: Int = .max) {
        self.limit = limit
    }

    public func start(_ handle: FileHandle) {
        Thread { [self] in
            var data = Data()
            while let chunk = try? handle.read(upToCount: 65536), !chunk.isEmpty {
                data.append(chunk.prefix(max(0, limit - data.count)))
            }
            let waiters = state.withLock { state in
                state.data = data
                defer { state.waiters = [] }
                return state.waiters
            }
            for waiter in waiters {
                waiter.resume(returning: data)
            }
        }.start()
    }

    public func data() async -> Data {
        await withCheckedContinuation { continuation in
            let read = state.withLock { state in
                if state.data == nil { state.waiters.append(continuation) }
                return state.data
            }
            if let read { continuation.resume(returning: read) }
        }
    }
}
