import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesImages

/// Real files from the vendors, in `Fixtures/openpgp`: Ubuntu 26.04's SHA256SUMS with its detached signature and
/// the "UEC Image Automatic Signing Key"; Fedora 44's cleartext-signed CHECKSUM and the "Fedora (44)" key, from a
/// keyserver and from fedoraproject.org/fedora.gpg.
@Suite struct OpenPGPTests {
    static let ubuntuFingerprint = "D2EB44626FDDC30B513D5BB71A5D6C4C7DB87C81"
    static let fedoraFingerprint = "36F612DCF27F7D1A48A835E4DBFCF71C6D9F90A6"

    static func fixture(_ name: String) throws -> Data {
        let url = try #require(Bundle.module.url(forResource: "Fixtures/openpgp/\(name)", withExtension: nil))
        return try Data(contentsOf: url)
    }

    func keys(_ name: String) throws -> [OpenPGP.PublicKey] {
        try OpenPGP.publicKeys(Self.fixture(name))
    }

    @Test func readsArmoredAndBinaryKeysAndTheirFingerprints() throws {
        #expect(try keys("ubuntu-cloudimage.asc").map(\.fingerprint).contains(Self.ubuntuFingerprint))
        #expect(try keys("fedora-44.asc").map(\.fingerprint).contains(Self.fedoraFingerprint))
        // fedoraproject.org publishes the keys of the current releases in one binary file.
        #expect(try keys("fedora.gpg").map(\.fingerprint).contains(Self.fedoraFingerprint))
    }

    @Test func verifiesUbuntusDetachedSignature() throws {
        try OpenPGP.verify(
            detached: Self.fixture("ubuntu-SHA256SUMS.gpg"), of: Self.fixture("ubuntu-SHA256SUMS"),
            keys: keys("ubuntu-cloudimage.asc"))
    }

    @Test func rejectsAChangedChecksumFile() throws {
        var sums = try Self.fixture("ubuntu-SHA256SUMS")
        sums[sums.startIndex] = sums[sums.startIndex] == UInt8(ascii: "0") ? UInt8(ascii: "1") : UInt8(ascii: "0")
        #expect(throws: OpenPGPError.badSignature) {
            try OpenPGP.verify(
                detached: Self.fixture("ubuntu-SHA256SUMS.gpg"), of: sums, keys: keys("ubuntu-cloudimage.asc"))
        }
    }

    @Test func rejectsASignatureByAnotherKey() throws {
        #expect(throws: OpenPGPError.unknownSigner) {
            try OpenPGP.verify(
                detached: Self.fixture("ubuntu-SHA256SUMS.gpg"), of: Self.fixture("ubuntu-SHA256SUMS"),
                keys: keys("fedora-44.asc"))
        }
    }

    @Test func verifiesFedorasCleartextSignatureAndReturnsTheText() throws {
        let message = String(decoding: try Self.fixture("fedora-44-CHECKSUM"), as: UTF8.self)
        let text = try OpenPGP.verify(cleartext: message, keys: keys("fedora.gpg"))
        #expect(text.hasPrefix("# Fedora-Cloud-Base-AmazonEC2-44-1.7.aarch64.raw.xz"))
        #expect(text.contains("SHA256 (Fedora-Cloud-Base-Generic-44-1.7.aarch64.qcow2) = "))
        #expect(!text.contains("PGP"))
    }

    @Test func rejectsAChangedCleartextMessage() throws {
        let message = String(decoding: try Self.fixture("fedora-44-CHECKSUM"), as: UTF8.self)
            .replacingOccurrences(of: "SHA256 (Fedora-Cloud-Base-Generic", with: "SHA256 (Fedora-Cloud-Base-Generlc")
        #expect(throws: OpenPGPError.badSignature) { try OpenPGP.verify(cleartext: message, keys: keys("fedora.gpg")) }
    }

    // Debian's InRelease carries RSA signatures by the archive keys' subkeys and an EdDSA one.
    @Test func verifiesDebiansInReleaseThroughTheArchiveKeysSubkeys() throws {
        let message = String(decoding: try Self.fixture("debian-trixie-InRelease"), as: UTF8.self)
        let primary = VendorKey.debianArchive13
        let keys = try OpenPGP.signingKeys(Data(primary.armored.utf8), primary: primary.fingerprint)

        #expect(keys.count > 1)
        #expect(try OpenPGP.verify(cleartext: message, keys: keys).contains("Suite: stable"))
        #expect(throws: OpenPGPError.unknownSigner) {
            try OpenPGP.verify(cleartext: message, keys: keys.filter { $0.fingerprint == primary.fingerprint })
        }
    }

    @Test func ignoresSubkeysOfAnotherPrimaryKey() throws {
        let keys = try OpenPGP.signingKeys(
            Data(VendorKey.debianArchive13.armored.utf8), primary: VendorKey.debianArchive12.fingerprint)
        #expect(keys.isEmpty)
    }

    @Test func canonicalisesTextToCRLF() {
        #expect(OpenPGP.canonicalText(Data("a\nb\r\nc\n".utf8)) == Data("a\r\nb\r\nc\r\n".utf8))
    }
}

/// The catalog's pinned keys, checked against the vendors' real checksum files.
@Suite struct CatalogSignatureTests {
    func image(_ id: String) throws -> GuestImage {
        try #require(GuestImage.catalog.first { $0.id == id })
    }

    @Test func everyPinnedKeyIsInItsBlock() throws {
        for image in GuestImage.catalog {
            for pinned in image.signingKeys {
                let keys = try OpenPGP.publicKeys(Data(pinned.armored.utf8))
                #expect(keys.contains { $0.fingerprint == pinned.fingerprint }, "\(image.id): \(pinned.fingerprint)")
            }
        }
    }

    @Test func trustsUbuntusSignedChecksums() throws {
        let image = try image("ubuntu-26.04")
        let text = try ImageCache.verifiedChecksums(
            OpenPGPTests.fixture("ubuntu-SHA256SUMS"), of: image,
            detachedSignature: OpenPGPTests.fixture("ubuntu-SHA256SUMS.gpg"))
        #expect(FileDigest.find(image.fileName, in: text, algorithm: .sha256) != nil)
    }

    @Test func trustsFedorasSignedChecksums() throws {
        let image = try image("fedora-44")
        let text = try ImageCache.verifiedChecksums(
            OpenPGPTests.fixture("fedora-44-CHECKSUM"), of: image, detachedSignature: nil)
        #expect(
            FileDigest.find(image.fileName, in: text, algorithm: .sha256)?.hex
                == "55c60a3b80d3616a08705afd0459e75fe9f03c54aba7a46e4002a41a72fa0d5b")
    }

    @Test func refusesChecksumsWhoseSignatureDoesNotVerify() throws {
        var sums = try OpenPGPTests.fixture("ubuntu-SHA256SUMS")
        sums.append(Data("0000000000000000000000000000000000000000000000000000000000000000 *extra.img\n".utf8))
        #expect(throws: ImageError.self) {
            try ImageCache.verifiedChecksums(
                sums, of: image("ubuntu-26.04"), detachedSignature: OpenPGPTests.fixture("ubuntu-SHA256SUMS.gpg"))
        }
        #expect(throws: ImageError.self) {
            try ImageCache.verifiedChecksums(sums, of: image("ubuntu-26.04"), detachedSignature: nil)
        }
    }
}
