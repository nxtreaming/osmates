import OSMatesApplication
import OSMatesDomain
import Synchronization

// A pasteboard that records what is written to it and when it is cleared, and counts changes as the Mac's does.
public final class FakeHostPasteboard: HostPasteboard {
    public struct Write: Equatable, Sendable {
        public var content: ClipboardContent
        public var concealed: Bool
        public var changeCount: Int
    }

    private let state = Mutex<(writes: [Write], clears: [Int], changeCount: Int)>(([], [], 0))

    public init() {}

    public var writes: [Write] {
        state.withLock { $0.writes }
    }

    // The change count after each clear.
    public var clears: [Int] {
        state.withLock { $0.clears }
    }

    public var changeCount: Int {
        state.withLock { $0.changeCount }
    }

    // What the person copies on the Mac, outside the worker.
    public func copyOnTheMac() -> Int {
        state.withLock { state in
            state.changeCount += 1
            return state.changeCount
        }
    }

    public func write(_ content: ClipboardContent, concealed: Bool) async -> Int {
        state.withLock { state in
            state.changeCount += 1
            state.writes.append(Write(content: content, concealed: concealed, changeCount: state.changeCount))
            return state.changeCount
        }
    }

    public func clear() async -> Int {
        state.withLock { state in
            state.changeCount += 1
            state.clears.append(state.changeCount)
            return state.changeCount
        }
    }
}
