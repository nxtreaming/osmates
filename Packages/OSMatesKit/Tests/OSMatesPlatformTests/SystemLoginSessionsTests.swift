import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesPlatform

// The login job's session from this Mac's security session and utmpx, and its record in a folder of the test's own
// (ADR-0123 point 4).
@Suite struct SystemLoginSessionsTests {
    let folder = FileManager.default.temporaryDirectory.appending(path: "osmates-login-\(UUID().uuidString)")

    @Test func readsTheSameSessionTwiceAndABootBeforeNow() throws {
        let sessions = SystemLoginSessions(folder: folder)

        let first = try sessions.current()
        let again = try sessions.current()

        #expect(first == again, "nothing changes between two reads in one session")
        if let booted = first.booted {
            #expect(booted <= .now)
            #expect(first.loggedIn.map { $0 >= booted } ?? true, "a console login comes after the boot")
        }
    }

    @Test func recordsTheSessionAndAnUnreadableRecordIsNone() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let sessions = SystemLoginSessions(folder: folder)
        let session = LoginSession(
            session: 100_007, booted: Date(timeIntervalSince1970: 1_790_000_000.123456),
            loggedIn: Date(timeIntervalSince1970: 1_790_000_090.5))
        #expect(sessions.recorded() == nil, "no record yet")

        try sessions.record(session)
        #expect(sessions.recorded() == session)
        #expect(sessions.file.lastPathComponent == "login-session.json")

        try Data("not json".utf8).write(to: sessions.file)
        #expect(sessions.recorded() == nil)
    }
}
