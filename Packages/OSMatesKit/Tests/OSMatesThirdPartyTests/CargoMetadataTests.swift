import Foundation
import OSMatesThirdParty
import Testing

// Fixtures: the agent's real `cargo metadata` for its three targets, trimmed, with the Mac's paths replaced.
@Suite struct CargoMetadataTests {
    static func metadata(_ system: String) throws -> CargoMetadata {
        let url = try #require(
            Bundle.module.url(forResource: "Fixtures/cargo-metadata-\(system)", withExtension: "json"))
        return try CargoMetadata.decoded(from: Data(contentsOf: url))
    }

    static func crate(_ name: String) throws -> URL {
        try #require(Bundle.module.url(forResource: "Fixtures/crates/\(name)", withExtension: nil))
    }

    static let windowsOnly = [
        "windows", "windows-collections", "windows-core", "windows-future", "windows-link", "windows-numerics",
        "windows-result", "windows-strings", "windows-sys", "windows-threading",
    ]

    static let common = [
        "block-buffer", "cfg-if", "cpufeatures", "crypto-common", "digest", "hybrid-array", "itoa", "memchr", "serde",
        "serde_core", "serde_json", "sha2", "typenum", "zmij",
    ]

    @Test func shipsNormalDependenciesOnly() throws {
        let linux = try Self.metadata("linux").shippedPackages().map(\.name)
        let macOS = try Self.metadata("macos").shippedPackages().map(\.name)
        let windows = try Self.metadata("windows").shippedPackages().map(\.name)

        #expect(linux == (Self.common + ["libc"]).sorted())
        #expect(macOS == linux)
        #expect(windows == (Self.common + Self.windowsOnly).sorted())
        // zvariant is a dev-dependency.
        for unshipped in [
            "serde_derive", "syn", "quote", "proc-macro2", "unicode-ident", "windows-implement", "osmates-agent",
            "zvariant",
        ] {
            #expect(!(linux + macOS + windows).contains(unshipped), "\(unshipped)")
        }
    }

    @Test func followsThePlatform() throws {
        let linux = Set(try Self.metadata("linux").shippedPackages().map(\.name))
        let macOS = Set(try Self.metadata("macos").shippedPackages().map(\.name))
        let windows = Set(try Self.metadata("windows").shippedPackages().map(\.name))

        #expect(linux.contains("libc") && macOS.contains("libc") && !windows.contains("libc"))
        #expect(windows.isSuperset(of: ["windows-sys", "windows-link"]))
        #expect(linux.isDisjoint(with: ["windows-sys", "windows-link"]))
    }

    @Test func findsLicenseFilesBesideTheManifest() throws {
        let names = { (crate: String) in
            try CargoMetadata.licenseFiles(in: Self.crate(crate), licenseFile: nil, crate: crate).map(
                \.lastPathComponent)
        }

        #expect(try names("serde-1.0.229") == ["LICENSE-APACHE", "LICENSE-MIT"])
        #expect(try names("windows-link-0.2.1") == ["license-apache-2.0", "license-mit"])
        #expect(try names("memchr-2.8.3") == ["COPYING", "LICENSE-MIT", "UNLICENSE"])
    }

    @Test func failsForACrateWithoutLicenseFile() throws {
        let folder = try Self.crate("no-license-1.0.0")

        #expect(throws: ThirdPartyError.missingLicenseFile("no-license")) {
            try CargoMetadata.licenseFiles(in: folder, licenseFile: nil, crate: "no-license")
        }
    }

    @Test func readsLicenseFileFieldWhenSet() throws {
        let files = try CargoMetadata.licenseFiles(
            in: Self.crate("terms-only-1.0.0"), licenseFile: "docs/TERMS.txt", crate: "terms-only")

        #expect(files.map(\.lastPathComponent) == ["TERMS.txt"])
    }
}
