import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// ADR-0203: an export checks each file against its entry.json and adds a manifest and checksums.
@Suite(.timeLimit(.minutes(1))) struct TrajectoryExportTests {
    let files = FakeHostFileSystem()
    let editions = FakeEditionSource(.pro())
    static let now = Date(timeIntervalSince1970: 1_800_000_000)

    var export: TrajectoryExport {
        TrajectoryExport(files: files, editions: editions, now: { Self.now })
    }

    // An entry's files and its entry.json, as a run writes them.
    @discardableResult
    func entry(_ folder: String, result: TrajectoryVerdict = .passed, tamper: Bool = false) throws -> TrajectoryEntry {
        let contents: [String: Data] = [
            "trajectory.json": Data("{\"schema_version\":\"ATIF-v1.6\"}\n".utf8),
            "events.jsonl": Data("{\"start\":0.5}\n".utf8),
            "images/\(String(repeating: "a", count: 64)).png": Data([0x89, 0x50, 0x4E, 0x47]),
            "video/video-1.mp4": Data(repeating: 7, count: 3000),
        ]
        var listed: [TrajectoryEntryFile] = []
        for (path, data) in contents.sorted(by: { $0.key < $1.key }) {
            files[file: folder + "/" + path] = data
            listed.append(
                TrajectoryEntryFile(path: path, bytes: UInt64(data.count), sha256: AuditDigest.sha256Hex(data)))
        }
        let name = (folder as NSString).lastPathComponent
        let entry = TrajectoryEntry(
            id: "t1-\(name)", task: TrajectoryTask(id: "t1", instruction: "Open Files.", machine: "ubuntu"),
            outcome: TrajectoryOutcome(result: result), eventCount: 1, steps: 4, files: listed)
        files[file: folder + "/entry.json"] = try entry.json
        if tamper {
            files[file: folder + "/events.jsonl"] = Data("{\"start\":9.9}\n".utf8)
        }
        return entry
    }

    @Test func copiesEachEntryWithAManifestAndChecksumsOfEveryFile() async throws {
        try entry("/runs/one/traj-1")
        try entry("/runs/one/traj-2", result: .failed)
        let result = try await export.export(["/runs/one"], to: "/out")
        #expect(result.entries == 2)
        #expect(result.skipped.isEmpty)
        #expect(result.manifest == "/out/manifest.json")
        let manifest = try JSONDecoder().decode(
            TrajectoryManifest.self, from: try #require(files[file: "/out/manifest.json"]))
        #expect(manifest.schemaVersion == "OSMates-trajectory-set-v1")
        #expect(manifest.created == AuditRecord.time(Self.now))
        #expect(manifest.entries.map(\.path) == ["traj-1", "traj-2"])
        #expect(manifest.entries.map(\.outcome.result) == [.passed, .failed])
        #expect(
            manifest.entries[0].sha256 == AuditDigest.sha256Hex(try #require(files[file: "/out/traj-1/entry.json"])))
        let sums = TrajectoryChecksums.parse(
            String(decoding: try #require(files[file: "/out/SHA256SUMS"]), as: UTF8.self))
        // Every file of every entry, entry.json included, and the manifest: as `shasum -a 256 -c` checks them.
        #expect(sums.count == 2 * 5 + 1)
        #expect(result.files == sums.count)
        for (path, sha256) in sums {
            let data = try #require(files[file: "/out/" + path], "\(path)")
            #expect(AuditDigest.sha256Hex(data) == sha256, "\(path)")
        }
        #expect(sums.map(\.path).contains("traj-2/video/video-1.mp4"))
    }

    @Test func leavesOutAnEntryWhoseFileChangedAndSaysWhy() async throws {
        try entry("/runs/one/traj-1")
        try entry("/runs/one/traj-2", tamper: true)
        let result = try await export.export(["/runs/one"], to: "/out")
        #expect(result.entries == 1)
        #expect(result.skipped.map(\.path) == ["/runs/one/traj-2"])
        #expect(result.skipped[0].problem.contains("events.jsonl"))
        #expect(files[file: "/out/traj-2/entry.json"] == nil)
        let sums = TrajectoryChecksums.parse(
            String(decoding: try #require(files[file: "/out/SHA256SUMS"]), as: UTF8.self))
        #expect(!sums.contains { $0.path.hasPrefix("traj-2/") })
    }

    @Test func keepsOnlyTheOutcomesAskedFor() async throws {
        try entry("/runs/one/traj-1")
        try entry("/runs/one/traj-2", result: .failed)
        let result = try await export.export(["/runs/one"], to: "/out", outcomes: [.passed])
        #expect(result.entries == 1)
        #expect(files[file: "/out/traj-2/entry.json"] == nil)
    }

    @Test func namesTwoEntriesOfOneNameApart() async throws {
        try entry("/runs/one/traj-1")
        try entry("/runs/two/traj-1")
        let result = try await export.export(["/runs/one/traj-1", "/runs/two/traj-1"], to: "/out")
        #expect(result.entries == 2)
        #expect(files[file: "/out/traj-1-2/entry.json"] != nil)
    }

    @Test func refusesAFolderInUseOrWithoutEntries() async throws {
        try entry("/runs/one/traj-1")
        files[file: "/out/kept.txt"] = Data("x".utf8)
        await #expect(throws: ServiceError.self) { _ = try await export.export(["/runs/one"], to: "/out") }
        await #expect(throws: ServiceError.self) { _ = try await export.export(["/nothing"], to: "/empty") }
        let free = TrajectoryExport(files: files, editions: FakeEditionSource(.free(.account)))
        await #expect(throws: ServiceError.editionRequired(.trajectories, .free(.account))) {
            _ = try await free.export(["/runs/one"], to: "/fresh")
        }
        #expect(try files.contents(of: "/fresh").isEmpty)
    }

    @Test func refusesAnEntryThatNamesAFileOutsideIt() async throws {
        var listed = try entry("/runs/one/traj-1")
        listed.files.append(TrajectoryEntryFile(path: "../secret", bytes: 1, sha256: "x"))
        files[file: "/runs/one/traj-1/entry.json"] = try listed.json
        let result = try await export.export(["/runs/one"], to: "/out")
        #expect(result.entries == 0)
        #expect(result.skipped.count == 1)
        #expect(!files.opened.contains { $0.contains("secret") })
    }
}
