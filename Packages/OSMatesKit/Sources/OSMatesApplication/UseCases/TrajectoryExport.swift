import Foundation
import OSMatesDomain

// An entry with a file that differs from its entry.json as it is copied is left out (ADR-0203).
public struct TrajectoryExport: Sendable {
    static let chunk = 1 << 20
    static let entryLimit: UInt64 = 64 << 20

    private let files: any HostFileSystem
    private let editions: any EditionSource
    private let now: @Sendable () -> Date

    public init(files: any HostFileSystem, editions: any EditionSource, now: @escaping @Sendable () -> Date = { .now })
    {
        self.files = files
        self.editions = editions
        self.now = now
    }

    // `sources` are entries' folders or folders of entries, such as a run's; `outcomes` nil keeps every entry.
    public func export(_ sources: [String], to folder: String, outcomes: Set<TrajectoryVerdict>? = nil) async throws
        -> TrajectoryExportResult
    {
        try await editions.require(.trajectories, .add)
        guard !sources.isEmpty else { throw ServiceError.invalidInput("Name a trajectory entry or a run's folder.") }
        let target = try files.resolve(folder).path
        guard try files.contents(of: target).isEmpty else {
            throw ServiceError.invalidInput("\(folder) is not empty; export into a new or empty folder.")
        }
        var skipped: [TrajectorySkippedEntry] = []
        var manifest: [TrajectoryManifest.Entry] = []
        var sums: [(path: String, sha256: String)] = []
        var names: Set<String> = []
        for path in try entries(in: sources) {
            let entry: TrajectoryEntry
            do {
                entry = try TrajectoryEntry.parse(
                    Data(try files.read(path + "/" + TrajectoryPaths.entry, limit: Self.entryLimit)))
            } catch {
                skipped.append(TrajectorySkippedEntry(path: path, problem: "Its entry.json does not read: \(error)"))
                continue
            }
            if let outcomes, !outcomes.contains(entry.outcome.result) { continue }
            let name = Self.name(for: path, taken: names)
            do {
                let copied = try await copy(entry, from: path, to: target + "/" + name)
                names.insert(name)
                sums += copied.map { (name + "/" + $0.path, $0.sha256) }
                let own = copied.first { $0.path == TrajectoryPaths.entry }
                manifest.append(
                    TrajectoryManifest.Entry(
                        path: name, id: entry.id, task: entry.task, outcome: entry.outcome, steps: entry.steps,
                        eventCount: entry.eventCount, files: entry.files.count,
                        bytes: copied.reduce(UInt64(0)) { $0 + $1.bytes }, sha256: own?.sha256 ?? ""))
            } catch {
                try? files.remove(target + "/" + name)
                skipped.append(TrajectorySkippedEntry(path: path, problem: ServiceError.text(of: error).description))
            }
        }
        let set = TrajectoryManifest(created: now(), entries: manifest)
        let written = try await create(target + "/" + TrajectoryPaths.manifest, try set.json)
        sums.append((TrajectoryPaths.manifest, written.sha256))
        _ = try await create(
            target + "/" + TrajectoryPaths.checksums, Data(TrajectoryChecksums.text(sums).utf8))
        return TrajectoryExportResult(
            folder: target, entries: manifest.count, files: sums.count, bytes: set.bytes + written.bytes,
            skipped: skipped)
    }

    // A folder with entry.json is an entry; any other's folders that have one are, by name.
    private func entries(in sources: [String]) throws -> [String] {
        var found: [String] = []
        for source in sources {
            let folder = try files.resolve(source).path
            if try files.item(at: folder + "/" + TrajectoryPaths.entry) != nil {
                found.append(folder)
                continue
            }
            let inside = try files.contents(of: folder).sorted().filter { name in
                (try? files.item(at: folder + "/" + name + "/" + TrajectoryPaths.entry)) != nil
            }
            guard !inside.isEmpty else {
                throw ServiceError.invalidInput("\(source) is neither a trajectory entry nor a folder of entries.")
            }
            found += inside.map { folder + "/" + $0 }
        }
        return found
    }

    static func name(for path: String, taken: Set<String>) -> String {
        let base = (path as NSString).lastPathComponent
        var name = base
        var number = 2
        while taken.contains(name) {
            name = "\(base)-\(number)"
            number += 1
        }
        return name
    }

    // entry.json and each file it lists, which must have the size and SHA-256 it gives.
    private func copy(_ entry: TrajectoryEntry, from source: String, to target: String) async throws
        -> [TrajectoryEntryFile]
    {
        var copied = [try await copy(source + "/" + TrajectoryPaths.entry, to: target + "/" + TrajectoryPaths.entry)]
        copied[0].path = TrajectoryPaths.entry
        for file in entry.files {
            var done = try await copy(source + "/" + file.path, to: target + "/" + file.path)
            done.path = file.path
            guard done.sha256 == file.sha256, done.bytes == file.bytes else {
                throw ServiceError.invalidInput(
                    "\(file.path) differs from its entry.json: \(done.bytes) bytes with SHA-256 \(done.sha256), not "
                        + "\(file.bytes) with \(file.sha256).")
            }
            copied.append(done)
        }
        return copied
    }

    private func copy(_ path: String, to destination: String) async throws -> TrajectoryEntryFile {
        let source = try files.openFile(path)
        let sink: any HostByteSink
        do {
            sink = try files.createFile(destination)
        } catch {
            await source.cancel()
            throw error
        }
        var bytes: UInt64 = 0
        do {
            while let data = try await source.read(upTo: Self.chunk) {
                bytes += UInt64(data.count)
                try await sink.write(data)
            }
            let digest = try await source.finish()
            _ = try await sink.finish()
            return TrajectoryEntryFile(path: destination, bytes: bytes, sha256: digest)
        } catch {
            await source.cancel()
            await sink.cancel()
            throw error
        }
    }

    private func create(_ path: String, _ data: Data) async throws -> TrajectoryEntryFile {
        let sink = try files.createFile(path)
        do {
            try await sink.write(data)
            return TrajectoryEntryFile(path: path, bytes: UInt64(data.count), sha256: try await sink.finish())
        } catch {
            await sink.cancel()
            throw error
        }
    }
}
