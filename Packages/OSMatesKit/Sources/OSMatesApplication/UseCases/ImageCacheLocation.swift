import Foundation
import OSMatesDomain
import Synchronization

// Where the image cache is (ADR-0068): the folder the person chose, found again on its own volume, or else the default
// folder, where downloads go while the chosen one can't be reached. A move copies the images first and commits once
// every copy is whole, so that a cut move leaves the cache where it was and the next move there goes on from its
// copies; the next use of the cache finishes a committed move's renames and removals.
public final class ImageCacheLocation: Sendable {
    public let defaultFolder: URL
    private let settings: any ImageCacheSettings
    private let volumes: any HostVolumes
    private let files: any ImageCacheFiles
    private let log: @Sendable (String) -> Void
    // Each finding of the folder and each step of a move that writes the record, one at a time.
    private let lock = Mutex(())

    public init(
        defaultFolder: URL, settings: any ImageCacheSettings, volumes: any HostVolumes, files: any ImageCacheFiles,
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.defaultFolder = URL(filePath: Self.path(defaultFolder), directoryHint: .isDirectory)
        self.settings = settings
        self.volumes = volumes
        self.files = files
        self.log = log
    }

    // Where downloads go now.
    public func folder() -> URL {
        lock.withLock { _ in place().url }
    }

    // Every folder that holds or may hold the cache's images, which no share or disc may be in or hold.
    public func folders() -> [URL] {
        let record = settings.imageCache
        let chosen = [record.folder, record.move?.to].compactMap { $0.map { Self.url($0.path) } }
        return [defaultFolder] + chosen
    }

    public func status(movingJob: JobID? = nil) -> ImageCacheStatus {
        lock.withLock { _ in currentStatus(movingJob: movingJob) }
    }

    // Checked and recorded at once, then copied while the caller holds the cache, then committed. `forbidden` are
    // OSMates' own folders, which the default one may be in.
    public func move(
        to path: String?, forbidden: [URL], shares: [(folder: URL, machine: String)],
        progress: @escaping @Sendable (MoveProgress) -> Void
    ) async throws -> ImageCacheMoveResult {
        let plan = try lock.withLock { _ in try self.plan(to: path, forbidden: forbidden, shares: shares) }
        let total = plan.copySizes.reduce(0, +)
        var copied: UInt64 = 0
        for (source, size) in zip(plan.sources, plan.copySizes) {
            let before = copied
            try await files.copy(from: source, to: plan.target) { report in
                progress(MoveProgress(copied: before + report.copied, checked: before + report.checked, total: total))
            }
            copied += size
        }
        try Task.checkCancellation()
        return lock.withLock { _ in
            if !plan.sources.isEmpty {
                commit(plan)
            }
            return ImageCacheMoveResult(
                status: currentStatus(movingJob: nil), copiedBytes: copied, items: plan.items, leftOn: plan.leftOn)
        }
    }

    // MARK: - Where it is

    private struct Place {
        var url: URL
        var chosen: ImageCacheFolder?
        var absence: ImageCacheAbsence?
    }

    private func place() -> Place {
        var record = settings.imageCache
        if let move = record.move, move.committed {
            finish(move, of: &record)
        }
        guard var chosen = record.folder else { return Place(url: defaultFolder, chosen: nil, absence: nil) }
        let found = locate(&chosen)
        if chosen != record.folder {
            record.folder = chosen
            settings.setImageCache(record)
        }
        switch found {
        case .found(let url): return Place(url: url, chosen: chosen, absence: nil)
        case .absent(let absence): return Place(url: defaultFolder, chosen: chosen, absence: absence)
        }
    }

    private enum Found {
        case found(URL)
        case absent(ImageCacheAbsence)
    }

    // A bookmark counts only when it resolves onto its own volume. One that finds nothing on an attached volume names
    // a folder the person removed, made again where it was while the folder that held it is there.
    private func locate(_ chosen: inout ImageCacheFolder) -> Found {
        if let resolved = volumes.resolve(chosen.bookmark), let volume = volumes.volume(holding: resolved.url),
            volume.id == chosen.volumeID
        {
            refresh(&chosen, at: resolved.url, on: volume, bookmarkAgain: resolved.isStale)
            return .found(resolved.url)
        }
        guard let volume = volumes.attached().first(where: { $0.id == chosen.volumeID }) else {
            return .absent(.notAttached)
        }
        let url = Self.url(Self.path(volume.url, under: chosen.pathOnVolume))
        if (try? files.survey(url)) == nil {
            do {
                try files.makeFolder(url)
                log("The image cache's folder \(url.path) was gone and is made again")
            } catch {
                return .absent(.missing)
            }
        }
        refresh(&chosen, at: url, on: volume, bookmarkAgain: true)
        return .found(url)
    }

    // Nil for the default folder.
    private func attached(_ chosen: ImageCacheFolder?) -> URL? {
        guard var chosen else { return defaultFolder }
        guard case .found(let url) = locate(&chosen) else { return nil }
        return url
    }

    private func refresh(_ chosen: inout ImageCacheFolder, at url: URL, on volume: HostVolume, bookmarkAgain: Bool) {
        chosen.path = Self.path(url)
        chosen.volumeName = volume.name
        chosen.pathOnVolume = Self.path(url, on: volume.url)
        if bookmarkAgain, let bookmark = try? volumes.bookmark(of: url) {
            chosen.bookmark = bookmark
        }
    }

    private func currentStatus(movingJob: JobID?) -> ImageCacheStatus {
        let here = place()
        let record = settings.imageCache
        let size = (try? files.survey(here.url))??.size ?? 0
        var leftInDefault: UInt64?
        if Self.path(here.url) != Self.path(defaultFolder), let left = try? files.survey(defaultFolder), left.items > 0
        {
            leftInDefault = left.size
        }
        let volume = here.chosen?.volumeName ?? volume(near: defaultFolder)?.name ?? ""
        return ImageCacheStatus(
            folder: here.chosen?.path ?? Self.path(defaultFolder), isDefault: here.chosen == nil, volume: volume,
            absence: here.absence, downloadsTo: Self.path(here.url), size: size, leftInDefault: leftInDefault,
            unfinishedMove: record.move.map { $0.to?.path ?? Self.path(defaultFolder) }, movingJob: movingJob)
    }

    // The volume of the nearest folder that exists: the default folder is made at the first download.
    private func volume(near url: URL) -> HostVolume? {
        var folder = url
        while true {
            if let volume = volumes.volume(holding: folder) { return volume }
            guard folder.pathComponents.count > 1 else { return nil }
            folder = folder.deletingLastPathComponent()
        }
    }

    // MARK: - A move

    private struct Plan {
        var target: URL
        // Nil for the default folder.
        var folder: ImageCacheFolder?
        var sources: [URL]
        var copySizes: [UInt64]
        var items: Int
        var leftOn: String?
    }

    // The images are in the chosen folder while it is there, and in the default folder, which holds what was
    // downloaded while it wasn't. A cut move to another folder goes, with the room its copies take.
    private func plan(to path: String?, forbidden: [URL], shares: [(folder: URL, machine: String)]) throws -> Plan {
        let here = place()
        var record = settings.imageCache
        var target = defaultFolder
        var volume: HostVolume?
        if let path, Self.path(Self.url(path)) != Self.path(defaultFolder) {
            let current = here.chosen == nil || here.absence != nil ? [] : [here.url]
            (target, volume) = try check(path, forbidden: forbidden + current, current: current, shares: shares)
        }
        let cut = record.move.flatMap { $0.committed ? nil : $0 }
        let cutHere = cut.map { ($0.to?.path ?? Self.path(defaultFolder)) == Self.path(target) } ?? false
        var candidates = here.chosen != nil && here.absence == nil ? [here.url] : []
        candidates.append(defaultFolder)
        var sources: [URL] = []
        var items = 0
        for candidate in candidates where Self.path(candidate) != Self.path(target) {
            guard let survey = try? files.survey(candidate), survey.items > 0 else { continue }
            sources.append(candidate)
            items += survey.items
        }
        let copySizes = try sources.map { try files.copySize(from: $0, to: target) }
        let needed = copySizes.reduce(0, +)
        if needed > 0 {
            let room = try files.room(at: target)
            if room.available < needed {
                throw ServiceError.insufficientSpace(
                    needed: needed, available: room.available, volume: room.name, purpose: .move)
            }
        }
        if let cut, !cutHere, let cutFolder = attached(cut.to) {
            files.discardCopies(in: cutFolder)
        }
        record.move = nil
        var folder: ImageCacheFolder?
        if let volume {
            folder = try made(target, on: volume)
        } else if (try? files.survey(target)) == nil {
            // OSMates' own folder in Caches, which the first download makes otherwise.
            if (try? files.survey(target.deletingLastPathComponent())) == nil {
                try files.makeFolder(target.deletingLastPathComponent())
            }
            try files.makeFolder(target)
        }
        if sources.isEmpty {
            // What a cut move copied there has no item left to come from.
            if cutHere {
                files.discardCopies(in: target)
            }
            record.folder = folder
        } else {
            record.move = ImageCacheRecord.Move(to: folder, from: sources.map(Self.path), committed: false)
        }
        settings.setImageCache(record)
        let leftOn = here.absence == .notAttached && here.chosen?.path != folder?.path ? here.chosen?.volumeName : nil
        return Plan(
            target: target, folder: folder, sources: sources, copySizes: copySizes, items: items, leftOn: leftOn)
    }

    // A folder of the person's on a local, writable APFS volume, which holds none of their files: a move would mix the
    // images with them. A folder that doesn't exist yet goes in one that does.
    private func check(
        _ path: String, forbidden: [URL], current: [URL], shares: [(folder: URL, machine: String)]
    ) throws -> (URL, HostVolume) {
        guard path.hasPrefix("/") else { throw ServiceError.imageCacheRefused(.notAFolder(folder: path)) }
        let url = Self.url(path)
        let shown = Self.path(url)
        let survey = try? files.survey(url)
        let parent = url.deletingLastPathComponent()
        let parentSurvey = survey == nil ? try? files.survey(parent) : nil
        guard survey != nil || parentSurvey != nil, let volume = volumes.volume(holding: survey == nil ? parent : url)
        else { throw ServiceError.imageCacheRefused(.notAFolder(folder: shown)) }
        if let refusal = volume.refusal {
            throw ServiceError.imageCacheRefused(.volume(refusal, volume: volume.name, format: volume.format))
        }
        let isCurrent = current.contains { Self.path($0) == shown }
        for own in forbidden where SharedFolder.overlap(url, own) && !(isCurrent && Self.path(own) == shown) {
            throw ServiceError.imageCacheRefused(.osmatesFolder(folder: shown))
        }
        if let share = shares.first(where: { SharedFolder.overlap(url, $0.folder) }) {
            throw ServiceError.imageCacheRefused(.shared(folder: shown, machine: share.machine))
        }
        if survey?.isInICloud == true || parentSurvey?.isInICloud == true {
            throw ServiceError.imageCacheRefused(.inICloud(folder: shown))
        }
        if survey?.holdsOtherFiles == true {
            throw ServiceError.imageCacheRefused(.holdsOtherFiles(folder: shown))
        }
        return (url, volume)
    }

    // Made once the move is sure to start, and bookmarked once it exists.
    private func made(_ url: URL, on volume: HostVolume) throws -> ImageCacheFolder {
        let shown = Self.path(url)
        if (try? files.survey(url)) == nil {
            do {
                try files.makeFolder(url)
            } catch {
                throw ServiceError.imageCacheRefused(.notAFolder(folder: shown))
            }
        }
        let bookmark: Data
        do {
            bookmark = try volumes.bookmark(of: url)
        } catch {
            throw ServiceError.storageFailed("A bookmark of \(shown) can't be made: \(error)")
        }
        return ImageCacheFolder(
            path: shown, bookmark: bookmark, volumeID: volume.id, volumeName: volume.name,
            pathOnVolume: Self.path(url, on: volume.url))
    }

    // The record names the target before the copies take their names, so that a cut commit is finished at the next
    // use of the cache.
    private func commit(_ plan: Plan) {
        var record = settings.imageCache
        record.folder = plan.folder
        let move = ImageCacheRecord.Move(to: plan.folder, from: plan.sources.map(Self.path), committed: true)
        record.move = move
        settings.setImageCache(record)
        finish(move, of: &record)
    }

    // Renames and removals only. A target whose volume went waits for a later use.
    private func finish(_ move: ImageCacheRecord.Move, of record: inout ImageCacheRecord) {
        guard let target = attached(move.to) else { return }
        var done = true
        for source in move.from {
            do {
                try files.commit(from: Self.url(source), to: target)
            } catch {
                done = false
                log("The image cache's move from \(source) is not finished: \(error)")
            }
        }
        guard done else { return }
        files.discardCopies(in: target)
        record.move = nil
        settings.setImageCache(record)
    }

    // MARK: - Paths

    static func url(_ path: String) -> URL {
        URL(filePath: path, directoryHint: .isDirectory).standardizedFileURL
    }

    // Without a trailing slash, as the person and the record name it.
    static func path(_ url: URL) -> String {
        let path = url.standardizedFileURL.path(percentEncoded: false)
        return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    private static func path(_ url: URL, on volume: URL) -> String {
        let root = path(volume)
        let full = path(url)
        guard root != "/" else { return full }
        return full.hasPrefix(root + "/") ? String(full.dropFirst(root.count)) : full
    }

    private static func path(_ volume: URL, under pathOnVolume: String) -> String {
        let root = path(volume)
        return root == "/" ? pathOnVolume : root + pathOnVolume
    }
}
