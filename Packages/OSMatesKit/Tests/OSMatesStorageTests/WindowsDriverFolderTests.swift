import CryptoKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesStorage
import Testing

// ADR-0114: the app's driver files go to a guest only as the set names them.
@Suite struct WindowsDriverFolderTests {
    let folder = FileManager.default.temporaryDirectory.appending(path: "WindowsDriverFolderTests-\(UUID())")
    let contents = Data("[Version]\r\nSignature=\"$WINDOWS NT$\"\r\n".utf8)

    var file: WindowsDriverFile {
        WindowsDriverFile(
            folder: "viogpudo", name: "viogpudo.inf",
            sha256: SHA256.hash(data: contents).map { String(format: "%02x", $0) }.joined())
    }

    func write(_ data: Data) throws {
        try FileManager.default.createDirectory(
            at: folder.appending(path: "viogpudo"), withIntermediateDirectories: true)
        try data.write(to: folder.appending(path: "viogpudo/viogpudo.inf"))
    }

    @Test func readsAFileWhoseDigestIsTheSets() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try write(contents)
        #expect(try WindowsDriverFolder(url: folder).contents(of: file) == contents)
    }

    @Test func refusesAMissingFileByItsName() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            _ = try WindowsDriverFolder(url: folder).contents(of: file)
            Issue.record("read")
        } catch let error as WindowsDriverFileError {
            guard case .missing(let missing, _) = error else {
                Issue.record("\(error)")
                return
            }
            #expect(missing == file && error.description.hasPrefix("The app's viogpudo/viogpudo.inf cannot be read"))
        }
    }

    @Test func refusesAChangedByteByItsName() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        var changed = contents
        changed[0] ^= 1
        try write(changed)
        do {
            _ = try WindowsDriverFolder(url: folder).contents(of: file)
            Issue.record("read")
        } catch let error as WindowsDriverFileError {
            guard case .changed(let named, _) = error else {
                Issue.record("\(error)")
                return
            }
            #expect(named == file && error.description.contains("viogpudo/viogpudo.inf has SHA-256"))
        }
    }

    // The set the app carries is the one in ThirdParty, which the app's WindowsDrivers folder copies.
    @Test func servesTheCurrentSetFromThirdParty() throws {
        let repository = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let drivers = WindowsDriverFolder(url: repository.appending(path: "ThirdParty/virtio-win"))
        let installer = WindowsDriverFolder(url: repository.appending(path: "ThirdParty"))
        // The build fetches WinFsp's installer, by the digest WindowsDriverTests checks.
        let winFsp = WindowsInstaller.winFsp
        for file in WindowsDriverSet.current.files where file.folder != winFsp.folder || file.name != winFsp.installer {
            _ = try (file.folder == winFsp.folder ? installer : drivers).contents(of: file)
        }
    }
}
