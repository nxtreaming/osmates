import Foundation
import Testing

// ADR-0150, ADR-0151, ADR-0160.
@Suite(.timeLimit(.minutes(1))) struct ReleaseRemoteTests {
    static let helper = "OSMates.app/Contents/Helpers/osmates-remoted"
    static let daemon = "OSMates.app/Contents/Helpers/osmatesd"
    // The programs that link neither SwiftNIO nor swift-certificates.
    static let plain = [
        "OSMates.app/Contents/MacOS/OSMates", "OSMates.app/Contents/Helpers/osmates",
        "OSMates.app/Contents/Helpers/OSMatesWorker.app/Contents/MacOS/OSMatesWorker",
    ]
    static let others = plain + [daemon]
    static let certificateMarkers = [" $s4X509", " $s9SwiftASN1", " CCryptoBoringSSL_SHA256"]

    // A release folder whose programs are text, each holding SwiftNIO's module names or not.
    static func app(nio: Set<String>, extra: [String: String] = [:]) throws -> URL {
        let folder = try ReleaseNotesTests.folder()
        for program in [helper] + others {
            let file = folder.appending(path: program)
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let text =
                (nio.contains(program)
                    ? "$s7NIOCore10ByteBufferVMn $s8NIOHTTP1 $s12NIOWebSocket $s4X509 CCryptoBoringSSL_SHA256"
                    : "$s13OSMatesDomain")
                + (extra[program] ?? "")
            try Data(text.utf8).write(to: file)
        }
        return folder
    }

    static func check(_ folder: URL) throws -> (status: Int32, error: String) {
        let outcome = try ReleaseNotesTests.release("check_remote_reach \"$OUT/OSMates.app\"", in: folder)
        return (outcome.status, outcome.error)
    }

    @Test func acceptsTheHelperAlone() throws {
        let folder = try Self.app(nio: [Self.helper])
        defer { try? FileManager.default.removeItem(at: folder) }
        let outcome = try Self.check(folder)
        #expect(outcome.status == 0, "\(outcome.error)")
    }

    @Test(arguments: others)
    func refusesAnotherProgramThatLinksIt(_ program: String) throws {
        let folder = try Self.app(nio: [Self.helper, program])
        defer { try? FileManager.default.removeItem(at: folder) }
        let outcome = try Self.check(folder)
        #expect(outcome.status == 1 && outcome.error.contains("links SwiftNIO"), "\(outcome.error)")
    }

    @Test func refusesAHelperWithoutIt() throws {
        let folder = try Self.app(nio: [])
        defer { try? FileManager.default.removeItem(at: folder) }
        let outcome = try Self.check(folder)
        #expect(outcome.status == 1 && outcome.error.contains("does not carry NIOCore"), "\(outcome.error)")
    }

    @Test func refusesAHelperThatCarriesLicensing() throws {
        let folder = try Self.app(nio: [Self.helper], extra: [Self.helper: " $s16OSMatesLicensing"])
        defer { try? FileManager.default.removeItem(at: folder) }
        let outcome = try Self.check(folder)
        #expect(outcome.status == 1 && outcome.error.contains("carries OSMatesLicensing"), "\(outcome.error)")
    }

    @Test(arguments: plain, certificateMarkers)
    func refusesTheCertificateLibrariesOutsideTheHelperAndOsmatesd(_ program: String, _ marker: String) throws {
        let folder = try Self.app(nio: [Self.helper], extra: [program: marker])
        defer { try? FileManager.default.removeItem(at: folder) }
        let outcome = try Self.check(folder)
        #expect(outcome.status == 1 && outcome.error.contains("swift-certificates or BoringSSL"), "\(outcome.error)")
    }

    // The credential authority's, without SwiftNIO.
    @Test func acceptsTheCertificateLibrariesInOsmatesd() throws {
        let folder = try Self.app(nio: [Self.helper], extra: [Self.daemon: Self.certificateMarkers.joined()])
        defer { try? FileManager.default.removeItem(at: folder) }
        let outcome = try Self.check(folder)
        #expect(outcome.status == 0, "\(outcome.error)")
    }

    @Test(arguments: [helper, others[0]])
    func refusesTheDebugTestDefaultsInARelease(_ program: String) throws {
        let folder = try Self.app(nio: [Self.helper], extra: [program: " OSMATES_REMOTE_TEST_OUTGOING_IDENTITY"])
        defer { try? FileManager.default.removeItem(at: folder) }
        let outcome = try Self.check(folder)
        #expect(outcome.status == 1 && outcome.error.contains("OSMATES_REMOTE_TEST_"), "\(outcome.error)")
    }
}
