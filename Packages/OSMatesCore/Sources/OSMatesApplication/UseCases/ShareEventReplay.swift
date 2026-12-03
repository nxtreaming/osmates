import Foundation
import OSMatesDomain

// virtio-fs carries no notice of the Mac's changes to a guest's watchers (ADR-0082 point 4). The agent sets a time only
// to the one it reads, so a replay never changes a file.
public actor ShareEventReplay {
    public struct Host: Sendable {
        public var watcher: any FolderWatcher
        public var files: any HostFileSystem

        public init(watcher: any FolderWatcher, files: any HostFileSystem) {
            self.watcher = watcher
            self.files = files
        }
    }

    public struct Timing: Sendable {
        // FSEvents' latency, which makes a window of changes.
        public var window: Duration
        // How long a replayed path's time and size mark an event of it as the replay's own.
        public var echo: Duration

        public init(window: Duration = .milliseconds(100), echo: Duration = .seconds(5)) {
            self.window = window
            self.echo = echo
        }
    }

    public typealias Send = @Sendable ([ShareReplay]) async throws -> ShareReplayResult
    public typealias Record = @Sendable (VirtualMachineEvent.Kind) async -> Void

    static let memoLimit = 65_536
    // One file saved by rename can read stale alone; a client that keeps times stale does so batch after batch.
    static let staleBatches = 3

    private struct Seen {
        var seconds: Int64
        var nanoseconds: UInt32
        var size: UInt64
        var at: ContinuousClock.Instant
    }

    private let host: Host
    private let engine: VirtualMachineEngineKind
    private let system: GuestOperatingSystem
    private let timing: Timing
    private let send: Send
    private let record: Record
    private let log: @Sendable (String) -> Void
    private var watching: Task<Void, Never>?
    private var memo: [[UInt8]: Seen] = [:]
    public private(set) var offReason: String?
    private var staleInARow = 0

    public init(
        host: Host, engine: VirtualMachineEngineKind, system: GuestOperatingSystem, timing: Timing = Timing(),
        send: @escaping Send, record: @escaping Record, log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.host = host
        self.engine = engine
        self.system = system
        self.timing = timing
        self.send = send
        self.record = record
        self.log = log
    }

    // Writable shares with events on, and on Linux read-only ones too, whose cached pages the agent drops.
    public func serve(_ shares: [SharedFolder], root: String) {
        watching?.cancel()
        watching = nil
        guard offReason == nil else { return }
        let watched = shares.filter { $0.events && (!$0.readOnly || system == .linux) }
        guard !watched.isEmpty else { return }
        let paths = SharePaths(shares: watched, guestRoot: root)
        // The engine writes the guest's changes from this process, Virtualization.framework from one of Apple's.
        let stream = host.watcher.watch(
            watched.map { $0.folder.path(percentEncoded: false) }, latency: timing.window,
            ignoringSelf: engine == .hypervisor)
        watching = Task { [weak self] in
            for await batch in stream {
                guard let self, !Task.isCancelled else { return }
                await self.replay(batch, through: paths)
            }
        }
    }

    public func stop() {
        watching?.cancel()
        watching = nil
    }

    func replay(_ batch: [FolderChange], through paths: SharePaths) async {
        var seen = Set<[UInt8]>()
        var items: [(path: String, share: SharedFolder)] = []
        for change in batch {
            guard let (share, _) = paths.guestPath(of: change.path) else { continue }
            var path = change.path
            // A gone item replays its folder, where it went from.
            if !change.mustScan, host.files.status(of: path) == nil {
                path = Self.folder(of: path)
                guard paths.guestPath(of: path) != nil else { continue }
            }
            if seen.insert(Array(path.utf8)).inserted {
                items.append((path, share))
            }
        }
        if items.count > ShareReplay.maximumItems {
            var folders = Set<[UInt8]>()
            let collapsed = items.compactMap { item -> (path: String, share: SharedFolder)? in
                let folder = Self.folder(of: item.path)
                guard paths.guestPath(of: folder) != nil, folders.insert(Array(folder.utf8)).inserted else {
                    return nil
                }
                return (folder, item.share)
            }
            await record(.shareReplayCollapsed(paths: items.count))
            items = collapsed
        }
        let now = ContinuousClock.now
        forgetOldEchoes(at: now)
        var replays: [ShareReplay] = []
        for item in items {
            guard let status = host.files.status(of: item.path),
                let (_, guestPath) = paths.guestPath(of: item.path)
            else { continue }
            // Virtualization.framework refuses a time on a share's own folder, so what only that folder would carry, a
            // deletion in it among them, reaches no watcher (ADR-0082 point 4).
            if engine == .virtualization, paths.isShareFolder(item.path) {
                continue
            }
            let key = Array(item.path.utf8)
            if let last = memo[key], last.seconds == status.modifiedSeconds,
                last.nanoseconds == status.modifiedNanoseconds, last.size == status.size,
                now - last.at < timing.echo
            {
                continue
            }
            memo[key] = Seen(
                seconds: status.modifiedSeconds, nanoseconds: status.modifiedNanoseconds, size: status.size, at: now)
            replays.append(
                ShareReplay(
                    path: guestPath, seconds: status.modifiedSeconds, nanoseconds: status.modifiedNanoseconds,
                    readOnly: item.share.readOnly))
        }
        var start = 0
        while start < replays.count, offReason == nil {
            let end = min(start + ShareReplay.maximumItems, replays.count)
            do {
                let result = try await send(Array(replays[start..<end]))
                for failure in result.failed.prefix(3) {
                    log("The guest could not replay \(failure.path): \(failure.error)")
                }
                if result.replayed > 0 {
                    staleInARow = 0
                } else if !result.fresh {
                    staleInARow += 1
                }
                if staleInARow >= Self.staleBatches {
                    await turnOff("the guest reads the Mac's times late, so a replay would set an older one")
                }
            } catch {
                log("The Mac's changes did not reach the guest: \(error)")
            }
            start = end
        }
    }

    static func folder(of path: String) -> String {
        guard let slash = path.lastIndex(of: "/"), slash != path.startIndex else { return "/" }
        return String(path[..<slash])
    }

    // The memo keeps the newest replays, up to `memoLimit`.
    private func forgetOldEchoes(at now: ContinuousClock.Instant) {
        guard memo.count > Self.memoLimit else { return }
        memo = memo.filter { now - $0.value.at < timing.echo }
        if memo.count > Self.memoLimit {
            let kept = memo.sorted { $0.value.at > $1.value.at }.prefix(Self.memoLimit / 2)
            memo = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
        }
    }

    private func turnOff(_ reason: String) async {
        guard offReason == nil else { return }
        offReason = reason
        watching?.cancel()
        watching = nil
        log("Share events are off: \(reason).")
        await record(.shareReplayOff(reason: reason))
    }
}
