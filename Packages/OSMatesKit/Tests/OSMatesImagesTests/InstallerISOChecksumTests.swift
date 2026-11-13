import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesImages

// The catalog's installer ISOs against their vendors' real checksum files in Fixtures/openpgp: Fedora 44's
// cleartext-signed CHECKSUM of its network install ISO, openSUSE Leap 16.0's SHA-512 file, and CentOS Stream 10's
// unsigned SHA256SUM (ADR-0204).
@Suite struct InstallerISOChecksumTests {
    func image(_ id: String) throws -> GuestImage {
        try #require(GuestImage.catalog.first { $0.id == id })
    }

    // The pinned digest is the one the Fedora 44 key signed.
    @Test func fedoraWorkstationsDigestIsTheOneFedoraSigned() throws {
        let image = try image("fedora-44-workstation-iso")
        let message = String(decoding: try OpenPGPTests.fixture("fedora-44-everything-CHECKSUM"), as: UTF8.self)
        let keys = try OpenPGP.signingKeys(
            Data(VendorKey.fedora44.armored.utf8), primary: VendorKey.fedora44.fingerprint)
        let text = try OpenPGP.verify(cleartext: message, keys: keys)
        #expect(FileDigest.find(image.fileName, in: text, algorithm: .sha256) == image.digest)
        #expect(image.digest != nil)
    }

    // openSUSE signs its SHA-512 files with version 3 signatures, which this verifier does not read: the signature was
    // checked with GnuPG on 2026-11-13 (ADR-0204), and the pinned digest is the one the file lists.
    @Test func openSUSELeapsDigestIsTheOneItsChecksumFileLists() throws {
        let image = try image("opensuse-leap-16.0-iso")
        let sums = String(decoding: try OpenPGPTests.fixture("opensuse-leap-16.0.sha512"), as: UTF8.self)
        #expect(FileDigest.find(image.fileName, in: sums, algorithm: .sha512) == image.digest)
        #expect(image.digest?.algorithm == .sha512 && image.signature == nil)
    }

    // CentOS signs no checksum, so the file goes through as it came over HTTPS, and its BSD lines give the digest of
    // the ISO under its fixed name.
    @Test func centOSStreamsChecksumFileListsItsNewestISO() throws {
        let image = try image("centos-stream-10-iso")
        let data = try OpenPGPTests.fixture("centos-stream-10-boot.SHA256SUM")
        let text = try ImageCache.verifiedChecksums(data, of: image, detachedSignature: nil)
        #expect(text == String(decoding: data, as: UTF8.self))
        #expect(
            FileDigest.find(image.fileName, in: text, algorithm: .sha256)?.hex
                == "3f4c957d796f1b1cd84735135f759a486a8fe201a9b3ae11505c0c351a3255eb")
        #expect(FileDigest.find("CentOS-Stream-10-latest-aarch64-dvd1.iso", in: text, algorithm: .sha256) == nil)
    }
}
