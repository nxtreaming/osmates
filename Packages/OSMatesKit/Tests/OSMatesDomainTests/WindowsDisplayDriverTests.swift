import CryptoKit
import Foundation
import Testing

@testable import OSMatesDomain

@Suite struct WindowsDisplayDriverTests {
    // The files in ThirdParty/virtio-win are the ones virtio-win released: Windows checks their signature against
    // the catalog, so a changed byte would make Setup refuse the driver.
    @Test func carriesVirtioWinsFilesUnchanged() throws {
        let repository = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let folder = repository.appending(path: "ThirdParty/virtio-win/\(WindowsDisplayDriver.folder)")
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
                == WindowsDisplayDriver.files.keys.sorted())
        for (name, digest) in WindowsDisplayDriver.files {
            let hash = SHA256.hash(data: try Data(contentsOf: folder.appending(path: name)))
            #expect(hash.map { String(format: "%02x", $0) }.joined() == digest, "\(name)")
        }
    }
}
