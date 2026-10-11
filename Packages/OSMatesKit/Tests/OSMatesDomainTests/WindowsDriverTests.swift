import CryptoKit
import Foundation
import Testing

@testable import OSMatesDomain

@Suite struct WindowsDriverTests {
    // The files in ThirdParty/virtio-win are the ones virtio-win released: Windows checks their signature against
    // the catalog, so a changed byte would make it refuse the driver.
    @Test func carriesVirtioWinsFilesUnchanged() throws {
        let repository = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        for driver in WindowsDriver.all {
            let folder = repository.appending(path: "ThirdParty/virtio-win/\(driver.folder)")
            #expect(
                try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() == driver.files.keys.sorted())
            #expect(driver.files[driver.setupFile] != nil, "\(driver.folder)")
            for (name, digest) in driver.files {
                let hash = SHA256.hash(data: try Data(contentsOf: folder.appending(path: name)))
                #expect(hash.map { String(format: "%02x", $0) }.joined() == digest, "\(name)")
            }
        }
    }
}
