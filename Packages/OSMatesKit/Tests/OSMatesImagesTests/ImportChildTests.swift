import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesImages

// osmatesd's children start through posix_spawn with only their pipes and the handed descriptors, from 3 on, moved
// clear of those numbers first (ADR-0117).
@Suite(.serialized, .timeLimit(.minutes(1))) struct ImageChildTests {
    var probe: URL {
        Bundle(for: ProbeLocator.self).bundleURL.deletingLastPathComponent().appending(path: "OSMatesUnpackerProbe")
    }

    func files(_ count: Int) throws -> [FileHandle] {
        try (0..<count).map { index in
            let url = FileManager.default.temporaryDirectory.appending(path: "osmates-child-\(UUID().uuidString)")
            try Data("file\(index)".utf8).write(to: url)
            defer { try? FileManager.default.removeItem(at: url) }
            return try FileHandle(forReadingFrom: url)
        }
    }

    @Test func theChildHoldsOnlyItsStreamsAndTheHandedFiles() async throws {
        let handed = try files(3)
        let ran = try await ImageChild.run(
            probe, arguments: ["--list-descriptors"], descriptors: handed.map(\.fileDescriptor), name: "the probe")
        let line = String(decoding: try #require(ran.line), as: UTF8.self)
        let parts = line.split(separator: ";", omittingEmptySubsequences: false)
        #expect(parts[0] == "0,1,2,3,4,5")
        #expect(parts[1] == "3=file0,4=file1,5=file2")
    }

    // Forty files take the test process's low descriptors, many of them among 3 to 42, and are handed in reverse:
    // each reaches the child in its own place, not in another's.
    @Test func descriptorsWhoseNumbersOverlapTheTargetsArriveIntact() async throws {
        let handed = try files(40)
        #expect(handed.contains { (3..<43).contains($0.fileDescriptor) })
        let ran = try await ImageChild.run(
            probe, arguments: ["--list-descriptors"], descriptors: handed.reversed().map(\.fileDescriptor),
            name: "the probe")
        let line = String(decoding: try #require(ran.line), as: UTF8.self)
        let expected = (0..<40).map { "\(3 + $0)=file\(39 - $0)" }.joined(separator: ",")
        #expect(line.split(separator: ";").last.map(String.init) == expected)
    }

    @Test func aCancelEndsTheChild() async throws {
        let started = ContinuousClock.now
        let run = Task {
            try await ImageChild.run(
                URL(filePath: "/bin/sleep"), arguments: ["30"], descriptors: [], name: "sleep")
        }
        try await Task.sleep(for: .milliseconds(200))
        run.cancel()
        await #expect(throws: CancellationError.self) { try await run.value }
        #expect(ContinuousClock.now - started < .seconds(10))
    }

    // The child ends without reading its input: the write fails with EPIPE, and no SIGPIPE ends this process.
    @Test func aChildThatReadsNoInputLeavesItsParentRunning() async throws {
        let ran = try await ImageChild.run(
            URL(filePath: "/usr/bin/true"), arguments: [], stdin: Data(count: 4 << 20), name: "true")
        #expect(ran.ending == "ended with status 0")
        try await Task.sleep(for: .milliseconds(200))
    }

    @Test func aChildThatCannotStartIsNamed() async throws {
        await #expect(throws: ImageError.childFailed("the probe", String(cString: strerror(ENOENT)))) {
            try await ImageChild.run(URL(filePath: "/nonexistent/osmatesd"), arguments: [], name: "the probe")
        }
    }
}

// The import child as osmatesd runs it: the manifest, the descriptors and its one line (ADR-0117).
@Suite(.serialized, .timeLimit(.minutes(1))) struct ImportChildTests {
    var reader: MachineImportReader {
        MachineImportReader(
            executable: Bundle(for: ProbeLocator.self).bundleURL.deletingLastPathComponent()
                .appending(path: "OSMatesUnpackerProbe"))
    }

    func machine() throws -> ImportTestFolder {
        let folder = try ImportTestFolder()
        try folder.write("Windows 11.vmx", ImportFixtures.vmx())
        try folder.write(
            "Windows 11.vmdk", ImportFixtures.sparseVMDK(SyntheticDisk.windowsDisk(), name: "Windows 11.vmdk"))
        return folder
    }

    @Test func surveysThroughTheChild() async throws {
        let folder = try machine()
        let survey = try await reader.survey(folder.source())
        #expect(survey.disk.file == "Windows 11.vmdk" && survey.systemUUID != nil && survey.layout == .vmx)
    }

    @Test func convertsThroughTheChild() async throws {
        let folder = try machine()
        let output = folder.root.appending(path: "out", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let source = try folder.source()
        let survey = try await reader.convert(source, into: output, limit: 1 << 30) { _ in }
        // The disk is the machine's smallest, 4 GiB, and holds only the source's data.
        let file = try FileHandle(forReadingFrom: output.appending(path: "disk.img"))
        defer { try? file.close() }
        let windows = SyntheticDisk.windowsDisk()
        #expect(try file.read(upToCount: windows.count) == windows)
        #expect(try file.seekToEnd() == max(survey.disk.virtualSize, MachineConfiguration.minimumDiskSize))
    }

    @Test func aRefusalComesBackWithNamesOnlyFromTheEntries() async throws {
        let folder = try ImportTestFolder()
        try folder.write("a.vmdk", ImportFixtures.sparseVMDK(SyntheticDisk.windowsDisk(), name: "a.vmdk"))
        try folder.write("b.vmdk", ImportFixtures.sparseVMDK(SyntheticDisk.windowsDisk(), name: "b.vmdk"))
        await #expect(throws: ImportProblem.severalWindowsDisks) { try await reader.survey(folder.source()) }
        let manifest = MachineImportReader.Manifest(folder: nil, chosen: nil, entries: ["a.vmdk"], files: ["a.vmdk"])
        let checked = try MachineImportReader.checked(.refused(.stillOpen(file: "/etc/passwd")), sent: manifest)
        #expect(checked == .refused(.stillOpen(file: "a file")))
    }

    // A survey may name only entries sent, and the child cannot claim what only osmatesd decides.
    @Test func theParentRefusesNamesAndProblemsTheChildCannotGive() throws {
        let folder = try machine()
        let found = try folder.survey().survey
        let manifest = MachineImportReader.Manifest(
            folder: folder.root.path, chosen: nil, entries: folder.entries, files: folder.entries)
        #expect(try MachineImportReader.checked(.surveyed(found), sent: manifest) == .surveyed(found))
        var unknownDisk = found
        unknownDisk.disk.file = "../elsewhere.vmdk"
        var unknownOther = found
        unknownOther.leftBehind.append(.otherDisks(["/etc/hosts"]))
        var otherSource = found
        otherSource.sourceName = "Another Machine"
        for survey in [unknownDisk, unknownOther, otherSource] {
            #expect(throws: ImportProblem.malformed(.survey)) {
                try MachineImportReader.checked(.surveyed(survey), sent: manifest)
            }
            #expect(throws: ImportProblem.malformed(.survey)) {
                try MachineImportReader.checked(.converted(survey, written: 1), sent: manifest)
            }
        }
        for problem in [ImportProblem.identityInUse(machine: "mine"), .librarySource] {
            #expect(try MachineImportReader.checked(.refused(problem), sent: manifest) == .refused(.malformed(.survey)))
        }
    }

    @Test func aFileThatGrewOrWasTouchedSinceItsStampIsNamed() throws {
        let folder = try machine()
        let source = try folder.source()
        let disk = folder.root.appending(path: "Windows 11.vmdk")
        let before = try MachineImportReader.stamps(source)
        try MachineImportReader.unchanged(source, since: before)

        let handle = try FileHandle(forWritingTo: disk)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([0]))
        try handle.close()
        #expect(throws: ImportProblem.changedWhileRead(file: "Windows 11.vmdk")) {
            try MachineImportReader.unchanged(source, since: before)
        }

        let grown = try MachineImportReader.stamps(source)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: 60)], ofItemAtPath: disk.path)
        #expect(throws: ImportProblem.changedWhileRead(file: "Windows 11.vmdk")) {
            try MachineImportReader.unchanged(source, since: grown)
        }
    }
}

final class ProbeLocator {}
