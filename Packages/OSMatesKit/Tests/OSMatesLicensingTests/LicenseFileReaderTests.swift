import Foundation
import OSMatesDomain
import OSMatesLicensing
import Testing

// The one read of a license file that the app and `osmates license install` share (ADR-0095 point 3).
@Suite(.timeLimit(.minutes(1))) struct LicenseFileReaderTests {
    let folder = FileManager.default.temporaryDirectory.appending(path: "license-reader-\(UUID().uuidString)")

    func file(_ contents: Data) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: "Acme.osmateslicense")
        try contents.write(to: url)
        return url
    }

    @Test func readsTheWholeFile() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let contents = Data("a.b.c\n".utf8)

        #expect(try await LicenseFileReader.read(file(contents)) == contents)
    }

    @Test func stopsOneBytePastTheBound() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let contents = Data(repeating: 0x61, count: 1024 * 1024)

        let read = try await LicenseFileReader.read(file(contents))

        #expect(read.count == LicenseFile.maximumSize + 1)
    }

    @Test func aMissingFileIsUnreadable() async {
        await #expect {
            try await LicenseFileReader.read(folder.appending(path: "Missing.osmateslicense"))
        } throws: { error in
            guard case .unreadable = error as? LicenseError else { return false }
            return true
        }
    }
}
