import CoreServices
import Foundation
import OSMatesApplication
import OSMatesDomain

// FSEvents of folders of the Mac, per file, for a share's guest (ADR-0082 point 4). Paths come back below the folder
// as it was given, though FSEvents names the real one, such as /private/tmp for /tmp.
public struct FSEventsFolderWatcher: FolderWatcher {
    public init() {}

    public func watch(_ folders: [String], latency: Duration, ignoringSelf: Bool) -> AsyncStream<[FolderChange]> {
        let (stream, continuation) = AsyncStream.makeStream(
            of: [FolderChange].self, bufferingPolicy: .bufferingNewest(64))
        let roots = folders.map { folder in (given: folder, real: Self.realPath(of: folder)) }
        let watch = Watch(roots: roots, continuation: continuation)
        var flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagNoDefer
                | kFSEventStreamCreateFlagUseCFTypes)
        if ignoringSelf {
            flags |= FSEventStreamCreateFlags(kFSEventStreamCreateFlagIgnoreSelf)
        }
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passRetained(watch).toOpaque(), retain: nil,
            release: { info in
                guard let info else { return }
                Unmanaged<Watch>.fromOpaque(info).release()
            }, copyDescription: nil)
        let seconds = Double(latency.components.seconds) + Double(latency.components.attoseconds) / 1e18
        guard
            let eventStream = FSEventStreamCreate(
                nil, Self.callback, &context, roots.map(\.real) as CFArray,
                FSEventStreamEventId(kFSEventStreamEventIdSinceNow), seconds, flags)
        else {
            continuation.finish()
            return stream
        }
        let queue = DispatchQueue(label: "com.osmates.OSMates.share-events")
        FSEventStreamSetDispatchQueue(eventStream, queue)
        guard FSEventStreamStart(eventStream) else {
            FSEventStreamInvalidate(eventStream)
            FSEventStreamRelease(eventStream)
            continuation.finish()
            return stream
        }
        let owned = OwnedStream(eventStream)
        continuation.onTermination = { _ in
            queue.async { owned.end() }
        }
        return stream
    }

    // realpath(3), which keeps /private where FSEvents names it; URL's resolution drops it.
    static func realPath(of folder: String) -> String {
        guard let resolved = realpath(folder, nil) else { return folder }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private static let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
        guard let info else { return }
        let watch = Unmanaged<Watch>.fromOpaque(info).takeUnretainedValue()
        guard let names = Unmanaged<CFArray>.fromOpaque(paths).takeUnretainedValue() as? [String] else { return }
        var changes: [FolderChange] = []
        for index in 0..<min(count, names.count) {
            let flag = Int(flags[index])
            let mustScan =
                flag & (kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagRootChanged) != 0
            if let path = watch.given(names[index]) {
                changes.append(FolderChange(path: path, mustScan: mustScan))
            }
        }
        if !changes.isEmpty {
            watch.continuation.yield(changes)
        }
    }

    // The stream's state, which FSEvents' queue alone reads after the stream starts.
    private final class Watch: @unchecked Sendable {
        let roots: [(given: String, real: String)]
        let continuation: AsyncStream<[FolderChange]>.Continuation

        init(roots: [(given: String, real: String)], continuation: AsyncStream<[FolderChange]>.Continuation) {
            self.roots = roots
            self.continuation = continuation
        }

        func given(_ path: String) -> String? {
            for root in roots {
                if path == root.real { return root.given }
                if path.hasPrefix(root.real + "/") { return root.given + path.dropFirst(root.real.count) }
            }
            return nil
        }
    }

    // Stopped and released once, on the stream's queue.
    private final class OwnedStream: @unchecked Sendable {
        private var stream: FSEventStreamRef?

        init(_ stream: FSEventStreamRef) {
            self.stream = stream
        }

        func end() {
            guard let stream else { return }
            self.stream = nil
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }
}
