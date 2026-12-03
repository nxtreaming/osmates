import CoreServices
import Foundation
import OSMatesApplication
import OSMatesDomain

// FSEvents of folders of the Mac, per file, for a share's guest (ADR-0082 point 4). Paths come back below the folder
// as it was given, though FSEvents names the real one, such as /private/tmp for /tmp.
public struct FSEventsFolderWatcher: FolderWatcher {
    // One path FSEvents names, with its flags.
    struct Event: Sendable {
        var path: String
        var flags: Int
    }

    // A stream of the real folders' events with FSEvents' latency in seconds and its creation flags, which hands each
    // batch to `deliver` in order; it returns what ends the stream, or nil when it could not start.
    typealias Source =
        @Sendable (
            _ folders: [String], _ latency: Double, _ flags: FSEventStreamCreateFlags,
            _ deliver: @escaping @Sendable ([Event]) -> Void
        ) -> (@Sendable () -> Void)?

    private let source: Source

    public init() {
        self.init(source: Self.fsEvents)
    }

    init(source: @escaping Source) {
        self.source = source
    }

    public func watch(_ folders: [String], latency: Duration, ignoringSelf: Bool) -> AsyncStream<[FolderChange]> {
        let (stream, continuation) = AsyncStream.makeStream(
            of: [FolderChange].self, bufferingPolicy: .bufferingNewest(64))
        let roots = folders.map { folder in Root(given: folder, real: Self.realPath(of: folder)) }
        var flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagNoDefer
                | kFSEventStreamCreateFlagUseCFTypes)
        if ignoringSelf {
            flags |= FSEventStreamCreateFlags(kFSEventStreamCreateFlagIgnoreSelf)
        }
        let seconds = Double(latency.components.seconds) + Double(latency.components.attoseconds) / 1e18
        let end = source(roots.map(\.real), seconds, flags) { events in
            let changes = Self.changes(of: events, below: roots)
            if !changes.isEmpty {
                continuation.yield(changes)
            }
        }
        guard let end else {
            continuation.finish()
            return stream
        }
        continuation.onTermination = { _ in end() }
        return stream
    }

    // realpath(3), which keeps /private where FSEvents names it; URL's resolution drops it.
    static func realPath(of folder: String) -> String {
        guard let resolved = realpath(folder, nil) else { return folder }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private struct Root: Sendable {
        var given: String
        var real: String
    }

    private static func changes(of events: [Event], below roots: [Root]) -> [FolderChange] {
        events.compactMap { event in
            guard let path = given(event.path, roots) else { return nil }
            let mustScan =
                event.flags & (kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagRootChanged) != 0
            return FolderChange(path: path, mustScan: mustScan)
        }
    }

    private static func given(_ path: String, _ roots: [Root]) -> String? {
        for root in roots {
            if path == root.real { return root.given }
            if path.hasPrefix(root.real + "/") { return root.given + path.dropFirst(root.real.count) }
        }
        return nil
    }

    // MARK: - FSEvents

    private static let fsEvents: Source = { folders, latency, flags, deliver in
        let delivery = Delivery(deliver)
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passRetained(delivery).toOpaque(), retain: nil,
            release: { info in
                guard let info else { return }
                Unmanaged<Delivery>.fromOpaque(info).release()
            }, copyDescription: nil)
        guard
            let eventStream = FSEventStreamCreate(
                nil, FSEventsFolderWatcher.callback, &context, folders as CFArray,
                FSEventStreamEventId(kFSEventStreamEventIdSinceNow), latency, flags)
        else { return nil }
        let queue = DispatchQueue(label: "com.osmates.OSMates.share-events")
        FSEventStreamSetDispatchQueue(eventStream, queue)
        guard FSEventStreamStart(eventStream) else {
            FSEventStreamInvalidate(eventStream)
            FSEventStreamRelease(eventStream)
            return nil
        }
        let owned = OwnedStream(eventStream)
        return { queue.async { owned.end() } }
    }

    private static let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
        guard let info else { return }
        let delivery = Unmanaged<Delivery>.fromOpaque(info).takeUnretainedValue()
        guard let names = Unmanaged<CFArray>.fromOpaque(paths).takeUnretainedValue() as? [String] else { return }
        delivery.deliver((0..<min(count, names.count)).map { Event(path: names[$0], flags: Int(flags[$0])) })
    }

    private final class Delivery: Sendable {
        let deliver: @Sendable ([Event]) -> Void

        init(_ deliver: @escaping @Sendable ([Event]) -> Void) {
            self.deliver = deliver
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
