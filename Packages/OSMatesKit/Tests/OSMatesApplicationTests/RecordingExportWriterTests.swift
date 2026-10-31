import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// An export: trajectory.json with images, trees and casts beside it, each checked against the index while it is
// copied (ADR-0101 point 16).
@Suite(.timeLimit(.minutes(1))) struct RecordingExportWriterTests {
    let files = FakeHostFileSystem()
    static let recording = URL(filePath: "/Recordings/m/rec-0123456789ab", directoryHint: .isDirectory)

    func export(_ exported: [RecordingFile]) -> RecordingExport {
        let machine = RecordedMachine(
            id: VirtualMachineID(), name: "dev", system: .linux, engine: .virtualization, setting: .on)
        let document = TrajectoryDocument(
            sessionID: "500@1", agent: TrajectoryAgent(name: "claude-code", version: "unknown"),
            steps: [TrajectoryStep(stepID: 1, timestamp: nil, source: .system, message: "m")])
        return RecordingExport(
            id: RecordingID(), machine: machine, isOpen: false, document: document, folder: Self.recording,
            files: exported, problems: [])
    }

    func file(_ file: String, _ data: Data?, sha256: String?) -> RecordingFile {
        if let data {
            files[file: Self.recording.appending(path: file).path(percentEncoded: false)] = data
        }
        return RecordingFile(file: file, name: RecordingFiles.exported(file), sha256: sha256)
    }

    @Test func refusesAFolderThatIsNotEmpty() async throws {
        files[file: "/out/keep.txt"] = Data("x".utf8)
        await #expect(throws: ServiceError.self) {
            try await RecordingExportWriter(files: files).write(export([]), to: "/out")
        }
        #expect(try files.contents(of: "/out") == ["keep.txt"])
    }

    @Test func copiesWithSHA256AndNamesWhatDiffers() async throws {
        let png = Data(repeating: 7, count: (1 << 20) + 5)
        let exported = [
            file("screens/a.png", png, sha256: AuditDigest.sha256Hex(png)),
            file("exec/job.cast", Data("changed".utf8), sha256: AuditDigest.sha256Hex(Data("original".utf8))),
            file("trees/3.json", nil, sha256: "x"),
        ]
        let problems = try await RecordingExportWriter(files: files).write(export(exported), to: "/out")
        #expect(problems.count == 2, "\(problems)")
        #expect(problems.contains { $0.hasPrefix("casts/job.cast differs from the recording's index") })
        #expect(problems.contains { $0.hasPrefix("trees/3.json is missing from the recording") })
        #expect(files[file: "/out/images/a.png"] == png)
        #expect(files[file: "/out/casts/job.cast"] == Data("changed".utf8), "the rest is written")
        #expect(files.fromGuest.isEmpty, "an export is OSMates' own files, not a guest's (ADR-0129)")
    }

    @Test func writesTheDocumentWithRelativePaths() async throws {
        let problems = try await RecordingExportWriter(files: files).write(export([]), to: "/out")
        #expect(problems.isEmpty)
        let document = try JSONDecoder().decode(
            TrajectoryDocument.self, from: try #require(files[file: "/out/trajectory.json"]))
        #expect(document.schemaVersion == "ATIF-v1.6" && document.steps.count == 1)
        #expect(RecordingFiles.exported("screens/ab.png") == "images/ab.png")
        #expect(RecordingFiles.exported("exec/job-0123456789ab.cast") == "casts/job-0123456789ab.cast")
        #expect(RecordingFiles.exported("trees/4.json") == "trees/4.json")
    }

    // As /var is /private/var, which a file is never created through.
    @Test func writesWhereTheFoldersPathLeads() async throws {
        files.alias("/var", to: "/private/var")
        _ = try await RecordingExportWriter(files: files).write(export([]), to: "/var/out")
        #expect(files[file: "/private/var/out/trajectory.json"] != nil)
    }
}
