import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// Changes a test sends to whoever watches the folders that hold them (ADR-0082).
public final class FakeFolderWatcher: FolderWatcher {
    public struct Watch: Sendable {
        public var folders: [String]
        public var latency: Duration
        public var ignoringSelf: Bool
    }

    private struct State {
        var watches: [(watch: Watch, continuation: AsyncStream<[FolderChange]>.Continuation, isOpen: Bool)] = []
    }

    private let state = Mutex(State())

    public init() {}

    public func watch(_ folders: [String], latency: Duration, ignoringSelf: Bool) -> AsyncStream<[FolderChange]> {
        let (stream, continuation) = AsyncStream.makeStream(of: [FolderChange].self)
        let index = state.withLock { state in
            state.watches.append(
                (Watch(folders: folders, latency: latency, ignoringSelf: ignoringSelf), continuation, true))
            return state.watches.count - 1
        }
        continuation.onTermination = { [weak self] _ in
            self?.state.withLock { $0.watches[index].isOpen = false }
        }
        return stream
    }

    // Every watch asked for, the ended ones too.
    public var watches: [Watch] {
        state.withLock { $0.watches.map(\.watch) }
    }

    // The watches still read.
    public var openWatches: [Watch] {
        state.withLock { $0.watches.filter(\.isOpen).map(\.watch) }
    }

    // A batch to each open watch with a folder that holds one of its paths.
    public func send(_ changes: [FolderChange]) {
        let continuations = state.withLock { state in
            state.watches.filter { entry in
                entry.isOpen
                    && changes.contains { change in
                        entry.watch.folders.contains { change.path == $0 || change.path.hasPrefix($0 + "/") }
                    }
            }.map(\.continuation)
        }
        for continuation in continuations {
            continuation.yield(changes)
        }
    }
}
