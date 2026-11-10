import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// The image cache's folders as real folders a test makes, with the items in them in memory: each folder's items and
// sizes, a cut move's whole copies, and whether the person's files or iCloud Drive are there. Folders on one of
// `volumes` move by rename (ADR-0068).
public final class FakeImageCacheFiles: ImageCacheFiles {
    public struct Folder: Hashable, Sendable {
        public var items: [String: UInt64] = [:]
        public var copies: Set<String> = []
        public var holdsOtherFiles = false
        public var isInICloud = false
    }

    private struct State {
        var folders: [String: Folder] = [:]
        var room: UInt64 = 1 << 40
        var copied: UInt64 = 0
        var cutAfter: Int?
        var failure: (any Error & Sendable)?
        var calls: [String] = []
        var holdsCopies = false
        var waiting: [CheckedContinuation<Void, Never>] = []
        var copying = false
    }

    private let volumes: FakeHostVolumes
    private let state = Mutex(State())

    public init(volumes: FakeHostVolumes) {
        self.volumes = volumes
    }

    // Makes the folder on disk, with its parents.
    public func put(_ items: [String: UInt64], in folder: URL, holdsOtherFiles: Bool = false, isInICloud: Bool = false)
    {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        state.withLock {
            $0.folders[Self.key(folder), default: Folder()].items.merge(items) { _, new in new }
            $0.folders[Self.key(folder)]?.holdsOtherFiles = holdsOtherFiles
            $0.folders[Self.key(folder)]?.isInICloud = isInICloud
        }
    }

    public func folder(_ url: URL) -> Folder {
        state.withLock { $0.folders[Self.key(url)] ?? Folder() }
    }

    public func setRoom(_ bytes: UInt64) {
        state.withLock { $0.room = bytes }
    }

    // A copy that stops, as a cancel or a full volume does, after this many items.
    public func cut(after items: Int?, with error: any Error & Sendable = CancellationError()) {
        state.withLock {
            $0.cutAfter = items
            $0.failure = items == nil ? nil : error
        }
    }

    // Whole copies a cut move left, as at osmatesd's start.
    public func putCopies(_ names: Set<String>, in folder: URL) {
        state.withLock { $0.folders[Self.key(folder), default: Folder()].copies.formUnion(names) }
    }

    // Copies wait before their first item until `releaseCopies()`.
    public func holdCopies() {
        state.withLock { $0.holdsCopies = true }
    }

    public func releaseCopies() {
        let waiting = state.withLock { state in
            state.holdsCopies = false
            defer { state.waiting = [] }
            return state.waiting
        }
        for waiter in waiting { waiter.resume() }
    }

    // A copy waits now.
    public var isCopying: Bool {
        state.withLock { $0.copying }
    }

    // What every copy wrote.
    public var copiedBytes: UInt64 {
        state.withLock { $0.copied }
    }

    public var calls: [String] {
        state.withLock { $0.calls }
    }

    public func survey(_ folder: URL) throws -> ImageCacheSurvey? {
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isFolder), isFolder.boolValue else {
            return nil
        }
        let found = self.folder(folder)
        return ImageCacheSurvey(
            size: found.items.values.reduce(0, +), items: found.items.count, holdsOtherFiles: found.holdsOtherFiles,
            isInICloud: found.isInICloud)
    }

    public func copySize(from source: URL, to target: URL) throws -> UInt64 {
        guard !sameVolume(source, target) else { return 0 }
        let (from, to) = (folder(source), folder(target))
        return from.items.filter { to.items[$0.key] == nil && !to.copies.contains($0.key) }.values.reduce(0, +)
    }

    public func copy(
        from source: URL, to target: URL, progress: @escaping @Sendable (MoveProgress) -> Void
    ) async throws {
        guard !sameVolume(source, target) else { return }
        let total = try copySize(from: source, to: target)
        await withCheckedContinuation { continuation in
            let waits = state.withLock { state in
                state.copying = true
                if state.holdsCopies { state.waiting.append(continuation) }
                return state.holdsCopies
            }
            if !waits { continuation.resume() }
        }
        defer { state.withLock { $0.copying = false } }
        var done: UInt64 = 0
        for (name, size) in folder(source).items.sorted(by: { $0.key < $1.key }) {
            let failure: (any Error & Sendable)? = state.withLock { state in
                let to = state.folders[Self.key(target)] ?? Folder()
                guard to.items[name] == nil, !to.copies.contains(name) else { return nil }
                if let left = state.cutAfter {
                    guard left > 0 else { return state.failure }
                    state.cutAfter = left - 1
                }
                state.folders[Self.key(target), default: Folder()].copies.insert(name)
                state.copied += size
                state.calls.append("copy \(name)")
                return nil
            }
            if let failure { throw failure }
            done += size
            progress(MoveProgress(copied: done, checked: done, total: total))
        }
    }

    public func commit(from source: URL, to target: URL) throws {
        let same = sameVolume(source, target)
        state.withLock { state in
            let from = state.folders[Self.key(source)] ?? Folder()
            var to = state.folders[Self.key(target)] ?? Folder()
            var left = from
            for (name, size) in from.items {
                if to.items[name] == nil {
                    guard to.copies.remove(name) != nil || same else { continue }
                    to.items[name] = size
                }
                left.items[name] = nil
            }
            state.folders[Self.key(source)] = left
            state.folders[Self.key(target)] = to
            state.calls.append("commit \(source.lastPathComponent)")
        }
    }

    public func discardCopies(in folder: URL) {
        state.withLock {
            $0.folders[Self.key(folder)]?.copies = []
            $0.calls.append("discard \(folder.lastPathComponent)")
        }
    }

    public func makeFolder(_ folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        state.withLock { $0.folders[Self.key(folder), default: Folder()] = Folder() }
    }

    public func room(at folder: URL) throws -> LibraryVolume {
        let name = volumes.volume(holding: folder)?.name ?? folder.path
        let room = state.withLock { $0.room }
        return LibraryVolume(name: name, available: room, free: room)
    }

    private func sameVolume(_ one: URL, _ other: URL) -> Bool {
        let first = volumes.volume(holding: one) ?? volumes.volume(holding: one.deletingLastPathComponent())
        let second = volumes.volume(holding: other) ?? volumes.volume(holding: other.deletingLastPathComponent())
        return first != nil && first?.id == second?.id
    }

    private static func key(_ url: URL) -> String {
        url.standardizedFileURL.path(percentEncoded: false).trimmingSuffix("/")
    }
}

extension String {
    fileprivate func trimmingSuffix(_ suffix: String) -> String {
        count > 1 && hasSuffix(suffix) ? String(dropLast(suffix.count)) : self
    }
}
