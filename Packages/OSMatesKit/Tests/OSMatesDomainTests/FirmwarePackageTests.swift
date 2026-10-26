import Foundation
import OSMatesDomain
import Testing

@Suite struct FirmwarePackageTests {
    // A change of suite or package that leaves the manifest, which the SBOM reads, as it was fails here (ADR-0087).
    @Test func matchesTheComponentManifest() throws {
        let repository = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: repository.appending(path: "ThirdParty/edk2/component.json"))
        let manifest = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let source = try #require(manifest["source"] as? [String: Any])
        let purl = try #require(manifest["purl"] as? String)

        for firmware in [FirmwarePackage.edk2, .edk2SecureBoot] {
            #expect(manifest["name"] as? String == "EDK2 (Debian \(firmware.suite)'s \(firmware.package))")
            #expect(source["url"] as? String == "https://packages.debian.org/\(firmware.suite)/\(firmware.package)")
            #expect(purl.hasPrefix("pkg:deb/debian/\(firmware.package)?"))
        }
    }
}
