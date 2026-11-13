import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesImages

// FreeBSD 15.1's cleartext-signed CHECKSUM.SHA512 of its arm64 VM images, as www.freebsd.org published it, in
// Fixtures/openpgp (ADR-0207).
@Suite struct FreeBSDImageChecksumTests {
    static let signed = "freebsd-15.1-arm64-vm-CHECKSUM.SHA512.asc"
    static let cloudImageDigest =
        "bd815da771a0bbae6cf6be9da0f23bbe6369336cf1310d166aee7b6be7662502"
        + "71800486a74b732a4498232471935b02ee587740c9f0b97ddce58a6729139db9"

    func image() throws -> GuestImage {
        try #require(GuestImage.catalog.first { $0.id == GuestImage.freeBSDID })
    }

    @Test func theReleaseKeySignedTheCloudImagesDigest() throws {
        let image = try image()
        let text = try ImageCache.verifiedChecksums(
            try OpenPGPTests.fixture(Self.signed), of: image, detachedSignature: nil)
        #expect(FileDigest.find(image.fileName, in: text, algorithm: .sha512)?.hex == Self.cloudImageDigest)
        // The file lists every image of the release; only the catalog's own name is taken.
        #expect(
            FileDigest.find(
                "FreeBSD-15.1-RELEASE-arm64-aarch64-BASIC-CLOUDINIT-zfs.raw.xz", in: text, algorithm: .sha512)?.hex
                != Self.cloudImageDigest)
    }

    @Test func refusesAChangedDigest() throws {
        let image = try image()
        var message = String(decoding: try OpenPGPTests.fixture(Self.signed), as: UTF8.self)
        message = message.replacingOccurrences(of: "= bd815da7", with: "= bd815da8")
        #expect(throws: ImageError.self) {
            try ImageCache.verifiedChecksums(Data(message.utf8), of: image, detachedSignature: nil)
        }
    }

    @Test func refusesAnotherKey() throws {
        var image = try image()
        image.signingKeys = [.fedora44]
        #expect(throws: ImageError.self) {
            try ImageCache.verifiedChecksums(
                try OpenPGPTests.fixture(Self.signed), of: image, detachedSignature: nil)
        }
    }

    // The key's primary fingerprint is the one FreeBSD publishes for its 15.1 release engineer.
    @Test func thePinnedKeyIsTheReleaseEngineers() throws {
        let keys = try OpenPGP.signingKeys(
            Data(VendorKey.freeBSD15.armored.utf8), primary: VendorKey.freeBSD15.fingerprint)
        #expect(keys.first?.fingerprint == "82563B84D0620EDC0DFB86413897F2E22E65AD3F")
    }
}
