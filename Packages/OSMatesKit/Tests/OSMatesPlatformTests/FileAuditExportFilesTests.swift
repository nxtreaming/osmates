import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPlatform
import Testing

// Exports in a real folder: hidden while written, named only once whole, never over another file (ADR-0196).
@Suite struct FileAuditExportFilesTests {
    let folder: String

    init() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "audit-export-\(UUID().uuidString)")
            .appending(path: "nested").path(percentEncoded: false)
    }

    func contents() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder).sorted()
    }

    func cleanUp() {
        try? FileManager.default.removeItem(atPath: (folder as NSString).deletingLastPathComponent)
    }

    @Test func writesUnderAHiddenNameUntilItFinishes() throws {
        defer { cleanUp() }
        let files = FileAuditExportFiles()
        let name = AuditExport.name(at: Date(timeIntervalSince1970: 1_790_100_000))
        let writer = try files.create(name, in: folder, unique: true)
        try writer.write(Data("one\n".utf8))
        try writer.write(Data("two\n".utf8))
        #expect(try contents() == [AuditExport.partialName(of: name)])
        #expect(try files.exports(in: folder).isEmpty)
        try writer.finish()
        #expect(try contents() == [name])
        #expect(try Data(contentsOf: URL(filePath: writer.path)) == Data("one\ntwo\n".utf8))
        #expect(writer.path == (folder as NSString).appendingPathComponent(name))
        let attributes = try FileManager.default.attributesOfItem(atPath: writer.path)
        #expect((attributes[.posixPermissions] as? Int) == 0o600)
        let made = try FileManager.default.attributesOfItem(atPath: folder)
        #expect((made[.posixPermissions] as? Int) == 0o700)
    }

    @Test func takesTheNextNameOrRefusesOne() throws {
        defer { cleanUp() }
        let files = FileAuditExportFiles()
        let name = "osmates-audit-2026-09-22T18-00-00Z.jsonl"
        for _ in 0..<2 {
            let writer = try files.create(name, in: folder, unique: true)
            try writer.finish()
        }
        #expect(
            AuditExport.ordered(try files.exports(in: folder)) == [name, "osmates-audit-2026-09-22T18-00-00Z-2.jsonl"])
        #expect(throws: AuditExportFileError.exists((folder as NSString).appendingPathComponent(name))) {
            try files.create(name, in: folder, unique: false)
        }
    }

    @Test func leavesNothingOfOneItDiscards() throws {
        defer { cleanUp() }
        let writer = try FileAuditExportFiles().create("osmates-audit-x-y-z-0000000000.jsonl", in: folder, unique: true)
        try writer.write(Data("half".utf8))
        writer.discard()
        #expect(try contents().isEmpty)
    }

    @Test func removesExportsOnly() throws {
        defer { cleanUp() }
        let files = FileAuditExportFiles()
        let writer = try files.create("osmates-audit-2026-09-22T18-00-00Z.jsonl", in: folder, unique: true)
        try writer.finish()
        FileManager.default.createFile(atPath: (folder as NSString).appendingPathComponent("notes.txt"), contents: nil)
        #expect(throws: AuditExportFileError.self) { try files.remove("notes.txt", in: folder) }
        try files.remove("osmates-audit-2026-09-22T18-00-00Z.jsonl", in: folder)
        #expect(try contents() == ["notes.txt"])
    }

    @Test func refusesAFileWhereTheFolderShouldBe() throws {
        defer { cleanUp() }
        try FileManager.default.createDirectory(
            atPath: (folder as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: folder, contents: nil)
        #expect(throws: AuditExportFileError.notAFolder(folder)) {
            try FileAuditExportFiles().create("osmates-audit-2026-09-22T18-00-00Z.jsonl", in: folder, unique: true)
        }
    }

    // ADR-0196: the person's daily export and its progress, one value each in a suite of its own.
    @Test func keepsTheDailyExportInOsmatesdsDefaults() throws {
        let suite = "com.osmates.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = DefaultsLibrarySettings(suite: suite)
        #expect(settings.auditExport == nil && settings.auditExportProgress == AuditExportProgress())
        let setting = AuditExportSetting(folder: "/Users/dat/Audit", keep: 7)
        let progress = AuditExportProgress(
            last: AuditExportRun(time: Date(timeIntervalSince1970: 1_790_100_000), outcome: .exported, folder: "/a"),
            folder: "/a", exported: AuditChainPoint(seq: 4, hash: AuditLine.genesis))
        settings.setAuditExport(setting)
        settings.setAuditExportProgress(progress)
        let other = DefaultsLibrarySettings(suite: suite)
        #expect(other.auditExport == setting && other.auditExportProgress == progress)
        settings.setAuditExport(nil)
        #expect(defaults.object(forKey: DefaultsLibrarySettings.auditExportKey) == nil)
        defaults.set(Data("garbage".utf8), forKey: DefaultsLibrarySettings.auditExportProgressKey)
        #expect(settings.auditExportProgress == AuditExportProgress())
    }
}
