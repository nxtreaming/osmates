import CryptoKit
import Foundation
import Testing

@testable import OSMatesDomain

@Suite struct SecureBootCertificateTests {
    static let certificates =
        [SecureBoot.platformKey] + SecureBoot.keyExchangeKeys + SecureBoot.signatureDatabase

    // An update that changes the code and not the manifest, which the SBOM reads, fails here (ADR-0087).
    @Test func matchesTheComponentManifest() throws {
        let repository = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: repository.appending(path: "ThirdParty/secureboot_objects/component.json"))
        let manifest = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let carried = try #require(manifest["carried"] as? [String: String])

        #expect(
            carried.filter { $0.key != "dbx (aarch64)" }
                == Dictionary(uniqueKeysWithValues: Self.certificates.map { ($0.name, $0.sha256) }))
        for certificate in Self.certificates {
            #expect(
                SHA256.hash(data: certificate.der).map { String(format: "%02x", $0) }.joined() == certificate.sha256,
                "\(certificate.name)")
        }
        let dbx = SecureBoot.hashList(
            SecureBoot.revokedImages.map(SecureBoot.bytes(ofHex:)), owner: SecureBoot.microsoft)
        #expect(SHA256.hash(data: dbx).map { String(format: "%02x", $0) }.joined() == carried["dbx (aarch64)"])
    }
}
