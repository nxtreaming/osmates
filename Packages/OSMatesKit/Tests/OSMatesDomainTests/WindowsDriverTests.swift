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

    // The engine's virtio functions carry OSMates' subsystem, 1af4:1101, which no model line names: each line also
    // lists its device's bare vendor and device, which Windows gives every PCI function as a compatible ID
    // (ADR-0057).
    @Test func bindsThroughTheINFsCompatibleID() throws {
        let repository = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        for driver in WindowsDriver.all {
            let text = try String(
                contentsOf: repository.appending(path: "ThirdParty/virtio-win/\(driver.folder)/\(driver.setupFile)"),
                encoding: .utf8)
            // A model line: a description, its install section, the hardware ID and the compatible IDs.
            let modern = text.split(whereSeparator: \.isNewline).compactMap { line -> [String]? in
                let fields = line.split(separator: "=", maxSplits: 1).last?.split(separator: ",") ?? []
                let ids = fields.dropFirst().map { $0.trimmingCharacters(in: .whitespaces) }
                return ids.first?.contains(/^PCI\\VEN_1AF4&DEV_10[4-7]/) == true ? ids : nil
            }
            #expect(!modern.isEmpty, "\(driver.setupFile)")
            for ids in modern {
                let device = String(ids[0].prefix("PCI\\VEN_1AF4&DEV_1041".count))
                #expect(ids.dropFirst().contains(device), "\(driver.setupFile): \(ids)")
                #expect(!ids.contains { $0.contains("SUBSYS_11011AF4") }, "\(driver.setupFile): \(ids)")
            }
        }
    }

    // WinFsp's exception covers only its unmodified installer, as its project released it (ADR-0043).
    @Test func carriesWinFspsInstallerUnchanged() throws {
        let repository = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let package = WindowsInstaller.winFsp
        let folder = repository.appending(path: "ThirdParty/\(package.folder)")
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
                == (package.files.keys + ["README.md", "component.json"]).sorted())
        #expect(package.files[package.installer] != nil)
        for (name, digest) in package.files {
            let hash = SHA256.hash(data: try Data(contentsOf: folder.appending(path: name)))
            #expect(hash.map { String(format: "%02x", $0) }.joined() == digest, "\(name)")
        }
    }

    // An update that changes the code and not the manifest, which the SBOM reads, fails here (ADR-0087).
    @Test func matchesTheComponentManifest() throws {
        let virtioWin = try Self.manifestFiles("virtio-win")
        let drivers = WindowsDriver.all.flatMap { driver in
            driver.files.map { ("\(driver.folder)/\($0.key)", $0.value) }
        }
        #expect(Dictionary(uniqueKeysWithValues: drivers) == virtioWin.filter { $0.key.contains("/") })

        #expect(try Self.manifestFiles("winfsp") == WindowsInstaller.winFsp.files)
    }

    static func manifestFiles(_ component: String) throws -> [String: String] {
        let repository = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: repository.appending(path: "ThirdParty/\(component)/component.json"))
        let manifest = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        return try #require(manifest["files"] as? [String: String])
    }
}
