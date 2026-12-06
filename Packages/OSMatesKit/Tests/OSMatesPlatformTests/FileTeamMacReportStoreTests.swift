import CryptoKit
import Foundation
import OSMatesDomain
import OSMatesPlatform
import OSMatesTesting
import Testing

// The last report, the state and each team's key are the person's files: 0600 in a 0700 folder, written whole, and
// a file OSMates didn't write reads as none (ADR-0239 point 8).
@Suite struct FileTeamMacReportStoreTests {
    let folder = FileManager.default.temporaryDirectory.appending(
        path: "team-report-\(UUID().uuidString)", directoryHint: .isDirectory)

    var store: FileTeamMacReportStore { FileTeamMacReportStore(folder: folder) }

    static func bytes(_ key: SymmetricKey) -> Data {
        key.withUnsafeBytes { Data($0) }
    }

    static func mode(_ url: URL) throws -> Int {
        try #require(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int)
    }

    @Test func aTeamsKeyIsMadeOnceAndKept() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let team = TeamMacReportSamples.team
        let key = try store.key(for: team)
        #expect(key.bitCount == 256)
        #expect(Self.bytes(try store.key(for: team)) == Self.bytes(key))
        let file = folder.appending(path: "\(team.rawValue).key")
        #expect(try Self.mode(file) == 0o600)
        #expect(try Self.mode(folder) == 0o700)
        #expect(try Data(contentsOf: file).count == 32)
    }

    @Test func theReportReadsBackOnlyAsWritten() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try store.setReport(TeamMacReportSamples.full)
        #expect(try store.report() == TeamMacReportSamples.full)
        let file = folder.appending(path: "report.json")
        #expect(try Self.mode(file) == 0o600)
        try Data(#"{"name":"Jane's MacBook"}"#.utf8).write(to: file)
        #expect(try store.report() == nil)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        try store.setReport(TeamMacReportSamples.minimal)
        try store.setReport(nil)
        #expect(try store.report() == nil)
    }

    @Test func aLinkIsNeverFollowed() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let elsewhere = folder.appending(path: "elsewhere.json")
        try TeamMacReportSamples.full.encoded().write(to: elsewhere)
        try FileManager.default.createSymbolicLink(
            at: folder.appending(path: "report.json"), withDestinationURL: elsewhere)
        #expect(throws: (any Error).self) { try store.report() }
    }

    @Test func forgettingATeamTakesOnlyItsFiles() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let team = TeamMacReportSamples.team
        let other = try #require(AccountTeamID("team_01jbvh7pn9e3sv4bzq4rqk4kzj"))
        let otherKey = try store.key(for: other)
        _ = try store.key(for: team)
        try store.setReport(TeamMacReportSamples.full)
        try store.setState(TeamMacReportState(team: team, status: .active, lastReport: .now))
        #expect(try store.state()?.isApproved == true)
        try store.forget(other)
        #expect(try store.report() == TeamMacReportSamples.full)
        #expect(try store.state()?.team == team)
        try store.forget(team)
        #expect(try store.report() == nil)
        #expect(try store.state() == nil)
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "\(team.rawValue).key").path))
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "\(other.rawValue).key").path))
        #expect(Self.bytes(try store.key(for: other)) != Self.bytes(otherKey))
    }
}
