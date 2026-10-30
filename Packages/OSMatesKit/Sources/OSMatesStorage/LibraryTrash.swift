import Darwin
import Foundation
import Synchronization
import os

// APFS takes tens of seconds to free a fragmented image, slowing other syncs, so deletes end here (ADR-0053).
public final class LibraryTrash: Sendable {
    public static let folderName = ".trash"
    public static let removeItem: @Sendable (URL) throws -> Void = { try FileManager.default.removeItem(at: $0) }
    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "storage")

    private struct Work {
        var items: [(item: URL, path: String)] = []
        var isRemoving = false
        var settling: [CheckedContinuation<Void, Never>] = []
    }

    public let folder: URL
    private let remove: @Sendable (URL) throws -> Void
    private let work = Mutex(Work())

    public init(library: URL, remove: @escaping @Sendable (URL) throws -> Void = LibraryTrash.removeItem) {
        folder = library.appending(path: Self.folderName, directoryHint: .isDirectory)
        self.remove = remove
    }

    // A file that still shares all its data with a clone costs APFS nothing to delete.
    public func discard(_ item: URL) throws {
        guard DiskImageFile.exists(item) else { return }
        for file in Self.regularFiles(in: item) where (try? DiskImageFile.fullClones(of: file)) ?? 1 > 1 {
            let size = Self.allocatedSize(of: file)
            let clock = ContinuousClock()
            let started = clock.now
            guard unlink(file.path) == 0 else { continue }
            Self.logDelete(
                of: file.path, size: size, took: clock.now - started, note: "; it still shared its data with a clone")
        }
        guard DiskImageFile.exists(item) else { return }
        let trashed = folder.appending(path: UUID().uuidString)
        do {
            if !DiskImageFile.exists(folder) {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                keepOutOfBackups()
            }
        } catch {
            throw StorageError.writeFailed(folder.path, error.localizedDescription)
        }
        guard rename(item.path, trashed.path) == 0 else {
            throw StorageError.writeFailed(item.path, String(cString: strerror(errno)))
        }
        schedule(trashed, was: item.path)
    }

    // Removes what an earlier osmatesd, or a worker that ended first, left in the trash.
    public func resume() {
        keepOutOfBackups()
        let items = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        for item in items {
            schedule(item, was: item.path)
        }
    }

    // Whatever the backup setting: what waits here is deleted (ADR-0124 point 6). A failure costs a backup copy only.
    private func keepOutOfBackups() {
        guard DiskImageFile.exists(folder) else { return }
        do {
            try FileMachineStore.setExcludedFromBackup(true, folder)
        } catch {
            Self.logger.error("The trash stays in backups: \(String(describing: error), privacy: .public)")
        }
    }

    // While something waits to be removed, the space it holds is not free yet.
    public var isRemoving: Bool {
        work.withLock { $0.isRemoving }
    }

    // Returns once nothing waits to be removed.
    public func settle() async {
        await withCheckedContinuation { continuation in
            let isIdle = work.withLock { work in
                guard work.isRemoving else { return true }
                work.settling.append(continuation)
                return false
            }
            if isIdle {
                continuation.resume()
            }
        }
    }

    // On a thread of its own while there is work: a GCD worker thread takes no I/O policy of its own (EINVAL).
    private func schedule(_ item: URL, was path: String) {
        let starts = work.withLock { work in
            work.items.append((item, path))
            defer { work.isRemoving = true }
            return !work.isRemoving
        }
        guard starts else { return }
        let thread = Thread { [self] in removeAll() }
        thread.name = "com.osmates.storage.trash"
        thread.start()
    }

    // IOPOL_THROTTLE is for long-running background I/O (setiopolicy_np(3)). A thread with an I/O policy of its own
    // has no QoS class, so the trash's thread runs at the default CPU priority.
    private func removeAll() {
        if setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_THREAD, IOPOL_THROTTLE) != 0 {
            Self.logger.error(
                "The trash removes at the default I/O policy: \(String(cString: strerror(errno)), privacy: .public)")
        }
        while let (item, path) = nextItem() {
            removeOne(item, was: path)
        }
    }

    private func nextItem() -> (URL, String)? {
        work.withLock { work in
            guard !work.items.isEmpty else {
                work.isRemoving = false
                for waiter in work.settling {
                    waiter.resume()
                }
                work.settling = []
                return nil
            }
            let next = work.items.removeFirst()
            return (next.item, next.path)
        }
    }

    private func removeOne(_ item: URL, was path: String) {
        let size = Self.allocatedSize(of: item)
        let clock = ContinuousClock()
        let started = clock.now
        do {
            try remove(item)
        } catch {
            Self.logger.error(
                "\(path, privacy: .public) stays in the trash for the next start: \(String(describing: error), privacy: .public)"
            )
            return
        }
        Self.logDelete(of: path, size: size, took: clock.now - started)
    }

    private static func logDelete(of path: String, size: UInt64, took: Duration, note: String = "") {
        logger.notice(
            "Deleting \(path, privacy: .public) (\(size.formatted(.byteCount(style: .file)), privacy: .public)) took \(took / .seconds(1), format: .fixed(precision: 1), privacy: .public) s\(note, privacy: .public)"
        )
    }

    private static func regularFiles(in item: URL) -> [URL] {
        var status = stat()
        guard lstat(item.path, &status) == 0 else { return [] }
        if status.st_mode & S_IFMT == S_IFREG { return [item] }
        guard status.st_mode & S_IFMT == S_IFDIR,
            let entries = FileManager.default.enumerator(
                at: item, includingPropertiesForKeys: [.isRegularFileKey], options: [])
        else { return [] }
        return entries.compactMap { $0 as? URL }.filter {
            (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }
    }

    private static func allocatedSize(of item: URL) -> UInt64 {
        regularFiles(in: item).reduce(0) { total, file in
            var status = stat()
            return total + (lstat(file.path, &status) == 0 ? UInt64(max(status.st_blocks, 0)) * 512 : 0)
        }
    }
}
