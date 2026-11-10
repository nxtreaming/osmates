import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization
import os

// The image cache's folders on disk (ADR-0068). An item is an entry, a folder that holds its record, or a partial
// download. A move's copy of an item waits beside its place as `.<name>.moving` while it is written and as
// `.<name>.moved` once it was read back whole, and takes the item's name at the commit.
public struct FileImageCacheFiles: ImageCacheFiles {
    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "images")

    private let isOneVolume: @Sendable (URL, URL) -> Bool

    public init() {
        isOneVolume = Self.sameVolume
    }

    // A test's folders taken as two volumes, so that its copies run on one.
    init(oneVolume: @escaping @Sendable (URL, URL) -> Bool) {
        isOneVolume = oneVolume
    }

    public func survey(_ folder: URL) throws -> ImageCacheSurvey? {
        guard Self.isFolder(folder) else { return nil }
        var survey = ImageCacheSurvey()
        for name in try FileManager.default.contentsOfDirectory(atPath: folder.path) {
            switch Self.kind(of: name, in: folder) {
            case .item:
                survey.items += 1
                survey.size += Self.allocated(folder.appending(path: name))
            case .other:
                survey.holdsOtherFiles = true
            case .ignored:
                continue
            }
        }
        let values = try? URL(filePath: folder.path).resourceValues(forKeys: [.isUbiquitousItemKey])
        survey.isInICloud = values?.isUbiquitousItem == true
        return survey
    }

    public func copySize(from source: URL, to target: URL) throws -> UInt64 {
        guard Self.isFolder(source), !isOneVolume(source, target) else { return 0 }
        var size: UInt64 = 0
        for name in try Self.items(in: source) where !Self.isWhole(name, from: source, in: target) {
            size += try BundleCopy(item: source.appending(path: name), into: target).total
        }
        return size
    }

    public func copy(
        from source: URL, to target: URL, progress: @escaping @Sendable (MoveProgress) -> Void
    ) async throws {
        guard Self.isFolder(source), !isOneVolume(source, target) else { return }
        var copies: [(name: String, copy: BundleCopy)] = []
        for name in try Self.items(in: source) where !Self.isWhole(name, from: source, in: target) {
            let moving = Self.moving(name, in: target)
            try? FileManager.default.removeItem(at: moving)
            copies.append((name, try BundleCopy(item: source.appending(path: name), into: moving)))
        }
        let total = copies.reduce(0) { $0 + $1.copy.total }
        let volume = Self.volumeName(of: target)
        let cancellation = Atomic(false)
        var done: UInt64 = 0
        for (name, copy) in copies {
            let before = done
            let moving = Self.moving(name, in: target)
            do {
                try await withTaskCancellationHandler {
                    try await DiskImageFile.offThread {
                        try copy.run(
                            volume: volume,
                            progress: { report in
                                progress(
                                    MoveProgress(
                                        copied: before + report.copied, checked: before + report.checked, total: total))
                            },
                            isCancelled: { cancellation.load(ordering: .relaxed) })
                    }
                } onCancel: {
                    cancellation.store(true, ordering: .relaxed)
                }
                try Task.checkCancellation()
            } catch {
                try? FileManager.default.removeItem(at: moving)
                throw error
            }
            let moved = Self.moved(name, in: target)
            try? FileManager.default.removeItem(at: moved)
            guard rename(moving.path, moved.path) == 0 else {
                throw StorageError.writeFailed(moved.path, String(cString: strerror(errno)))
            }
            done += copy.total
        }
    }

    // An item that is in place already only leaves `source`.
    public func commit(from source: URL, to target: URL) throws {
        guard Self.isFolder(source), Self.isFolder(target) else { return }
        let sameVolume = isOneVolume(source, target)
        for name in try Self.items(in: source) {
            let item = source.appending(path: name)
            let destination = target.appending(path: name)
            if !Self.exists(destination) {
                let moved = Self.moved(name, in: target)
                let from = Self.exists(moved) ? moved : sameVolume ? item : nil
                guard let from else {
                    Self.logger.error(
                        "\(item.path, privacy: .public) stays: \(target.path, privacy: .public) has no copy of it")
                    continue
                }
                guard rename(from.path, destination.path) == 0 else {
                    throw StorageError.writeFailed(destination.path, String(cString: strerror(errno)))
                }
                if from == item { continue }
            }
            do {
                try FileManager.default.removeItem(at: item)
            } catch {
                throw StorageError.writeFailed(item.path, error.localizedDescription)
            }
        }
    }

    public func discardCopies(in folder: URL) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        for name in names where name.hasPrefix(".") && (name.hasSuffix(".moving") || name.hasSuffix(".moved")) {
            do {
                try FileManager.default.removeItem(at: folder.appending(path: name))
            } catch {
                Self.logger.error(
                    "A move's copy stays at \(folder.appending(path: name).path, privacy: .public): \(String(describing: error), privacy: .public)"
                )
            }
        }
    }

    // Never its parents, as no library is made with its parents either (ADR-0159 point 5).
    public func makeFolder(_ folder: URL) throws {
        guard mkdir(folder.path, 0o755) == 0 || (errno == EEXIST && Self.isFolder(folder)) else {
            throw StorageError.writeFailed(folder.path, String(cString: strerror(errno)))
        }
    }

    public func room(at folder: URL) throws -> LibraryVolume {
        do {
            return try FileMachineStore.volume(holding: folder)
        } catch {
            throw StorageError.readFailed(folder.path, error.localizedDescription)
        }
    }

    // MARK: - Items

    private enum Kind {
        case item, other, ignored
    }

    // Hidden names are macOS's or a move's; an unpacking or an inspection is the cache's, which it removes itself.
    private static func kind(of name: String, in folder: URL) -> Kind {
        if name.hasPrefix(".") { return .ignored }
        let url = folder.appending(path: name)
        var status = stat()
        guard lstat(url.path, &status) == 0 else { return .ignored }
        switch status.st_mode & S_IFMT {
        case S_IFDIR:
            if exists(url.appending(path: ImageCacheLayout.recordName)) { return .item }
            return name.hasSuffix(".unpacking") || name.hasPrefix("inspect-") ? .ignored : .other
        case S_IFREG:
            return (name as NSString).pathExtension == ImageCacheLayout.partialExtension ? .item : .other
        default:
            return .other
        }
    }

    static func items(in folder: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { kind(of: $0, in: folder) == .item }
            .sorted()
    }

    // In place already, or copied whole by an earlier move from an item that hasn't changed since: an entry never
    // changes, and a partial download keeps its size and time while nothing writes it.
    private static func isWhole(_ name: String, from source: URL, in target: URL) -> Bool {
        if exists(target.appending(path: name)) { return true }
        let moved = moved(name, in: target)
        var copy = stat()
        var item = stat()
        guard lstat(moved.path, &copy) == 0, lstat(source.appending(path: name).path, &item) == 0 else { return false }
        if item.st_mode & S_IFMT == S_IFDIR { return copy.st_mode & S_IFMT == S_IFDIR }
        return copy.st_size == item.st_size && copy.st_mtimespec.tv_sec == item.st_mtimespec.tv_sec
            && copy.st_mtimespec.tv_nsec == item.st_mtimespec.tv_nsec
    }

    private static func moving(_ name: String, in folder: URL) -> URL {
        folder.appending(path: ".\(name).moving")
    }

    private static func moved(_ name: String, in folder: URL) -> URL {
        folder.appending(path: ".\(name).moved")
    }

    // What the item takes on disk, its folder's files counted.
    private static func allocated(_ url: URL) -> UInt64 {
        var status = stat()
        guard lstat(url.path, &status) == 0 else { return 0 }
        guard status.st_mode & S_IFMT == S_IFDIR else { return UInt64(max(status.st_blocks, 0)) * 512 }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
        return names.reduce(0) { $0 + allocated(url.appending(path: $1)) }
    }

    private static func exists(_ url: URL) -> Bool {
        var status = stat()
        return lstat(url.path, &status) == 0
    }

    private static func isFolder(_ url: URL) -> Bool {
        var status = stat()
        return stat(url.path, &status) == 0 && status.st_mode & S_IFMT == S_IFDIR
    }

    private static func sameVolume(_ one: URL, _ other: URL) -> Bool {
        var first = stat()
        var second = stat()
        return stat(nearest(one).path, &first) == 0 && stat(nearest(other).path, &second) == 0
            && first.st_dev == second.st_dev
    }

    private static func nearest(_ url: URL) -> URL {
        var folder = url
        while !exists(folder), folder.pathComponents.count > 1 {
            folder = folder.deletingLastPathComponent()
        }
        return folder
    }

    private static func volumeName(of folder: URL) -> String {
        (try? URL(filePath: nearest(folder).path).resourceValues(forKeys: [.volumeLocalizedNameKey]))?
            .volumeLocalizedName ?? folder.path
    }
}
