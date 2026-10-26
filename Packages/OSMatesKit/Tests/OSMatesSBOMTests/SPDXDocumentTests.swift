import Foundation
import OSMatesSBOM
import Testing

@Suite struct SPDXDocumentTests {
    static let created = Date(timeIntervalSince1970: 1_793_001_600)

    static func document() -> SPDXDocument {
        SPDXDocument(
            name: "OSMates 0.1.0",
            namespace: "https://osmates.com/spdx/OSMates-0.1.0-6f1c1f4e-0f1d-4a43-9d35-1f0a35a5b0a1",
            creationInfo: .init(created: created, creators: ["Tool: osmates-sbom"], licenseListVersion: "3.29"),
            packages: [
                .init(spdxID: OSMatesElement.app, name: "OSMates", versionInfo: "0.1.0", licenseDeclared: "MIT"),
                .init(
                    spdxID: "SPDXRef-Component-openssl", name: "OpenSSL libcrypto", versionInfo: "3.5.9",
                    downloadLocation: "https://www.openssl.org", licenseDeclared: "Apache-2.0",
                    externalRefs: [.purl("pkg:generic/openssl@3.5.9")]),
            ],
            files: [
                .init(
                    spdxID: "SPDXRef-File-openssl-LICENSE.txt", fileName: "./openssl/LICENSE.txt",
                    checksums: [.sha1(String(repeating: "a", count: 40)), .sha256(String(repeating: "b", count: 64))])
            ],
            relationships: [
                .init(SPDXDocument.identifier, .describes, OSMatesElement.app),
                .init(OSMatesElement.app, .staticLink, "SPDXRef-Component-openssl"),
                .init("SPDXRef-File-openssl-LICENSE.txt", .documentationOf, "SPDXRef-Component-openssl"),
            ],
            extractedLicenses: [])
    }

    @Test func writesTheFieldsSPDX23Requires() throws {
        let data = try Self.document().encoded()
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])

        #expect(json["spdxVersion"] as? String == "SPDX-2.3")
        #expect(json["dataLicense"] as? String == "CC0-1.0")
        #expect(json["SPDXID"] as? String == "SPDXRef-DOCUMENT")
        let namespace = try #require(json["documentNamespace"] as? String)
        #expect(namespace.contains(/^https:\/\/osmates\.com\/spdx\/OSMates-0\.1\.0-[0-9a-f-]{36}$/))
        let creation = try #require(json["creationInfo"] as? [String: Any])
        #expect(creation["creators"] as? [String] == ["Tool: osmates-sbom"])
        #expect(creation["created"] as? String == "2026-10-26T08:00:00Z")
        let package = try #require((json["packages"] as? [[String: Any]])?.last)
        #expect(package["SPDXID"] as? String == "SPDXRef-Component-openssl")
        #expect(package["filesAnalyzed"] as? Bool == false)
        #expect(package["downloadLocation"] as? String == "https://www.openssl.org")
        let file = try #require((json["files"] as? [[String: Any]])?.first)
        #expect((file["checksums"] as? [[String: String]])?.first?["algorithm"] == "SHA1")
        #expect(file["fileTypes"] as? [String] == ["DOCUMENTATION", "TEXT"])
        let relationship = try #require((json["relationships"] as? [[String: String]])?.first)
        #expect(
            relationship == [
                "spdxElementId": "SPDXRef-DOCUMENT", "relationshipType": "DESCRIBES",
                "relatedSpdxElement": "SPDXRef-OSMates",
            ])
    }

    @Test func encodesTheSameInputToTheSameBytes() throws {
        #expect(try Self.document().encoded() == Self.document().encoded())
    }

    @Test func decodesWhatItWrites() throws {
        let document = Self.document()

        #expect(try SPDXDocument.decoded(from: document.encoded()) == document)
    }

    @Test func refusesAnotherSpecVersion() throws {
        var json = try #require(JSONSerialization.jsonObject(with: Self.document().encoded()) as? [String: Any])
        json["spdxVersion"] = "SPDX-2.2"
        let data = try JSONSerialization.data(withJSONObject: json)

        #expect(throws: AcknowledgmentsError.unsupportedVersion("SPDX-2.2")) {
            try SPDXDocument.decoded(from: data)
        }
    }

    @Test func identifiersKeepOnlyWhatSPDXAllows() {
        #expect(
            SPDXDocument.identifier("File", "crates/serde-1.0.229/LICENSE-MIT")
                == "SPDXRef-File-crates-serde-1.0.229-LICENSE-MIT")
        #expect(SPDXDocument.identifier("Component", "secureboot_objects") == "SPDXRef-Component-secureboot-objects")
    }
}
