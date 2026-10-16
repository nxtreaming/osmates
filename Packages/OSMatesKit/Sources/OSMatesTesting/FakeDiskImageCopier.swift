import Foundation
import OSMatesApplication
import Synchronization

// Copies files as they are and says which it was asked for; `shared` lists the files that share their data, and
// `failing` those it cannot separate.
public final class FakeDiskImageCopier: DiskImageCopier {
    public struct Refused: Error, Equatable {}

    private let state = Mutex((clones: [URL](), separated: [URL](), shared: Set<URL>(), failing: Set<URL>()))

    public init(shared: Set<URL> = [], failing: Set<URL> = []) {
        state.withLock { state in
            state.shared = shared
            state.failing = failing
        }
    }

    public var clones: [URL] {
        state.withLock { $0.clones }
    }

    public var separated: [URL] {
        state.withLock { $0.separated }
    }

    public func clone(_ file: URL, to copy: URL) throws -> Duration {
        try FileManager.default.copyItem(at: file, to: copy)
        state.withLock { $0.clones.append(file) }
        return .zero
    }

    public func separate(_ file: URL) throws -> Duration? {
        try state.withLock { state in
            if state.failing.contains(file) { throw Refused() }
            guard state.shared.remove(file) != nil else { return nil }
            state.separated.append(file)
            return .milliseconds(1)
        }
    }
}
