import CryptoKit
import Foundation
import OSMatesTesting
import Testing

@testable import OSMatesDomain
@testable import OSMatesImages

// Loaders in `Fixtures/authenticode`: 1 KiB PE32+ programs, unsigned and signed by osslsigncode under a test CA that
// stands in for a db certificate, which make-authenticode-fixtures.sh makes; and the certificate tables of the shims
// on the catalog's Debian 13, Ubuntu 26.04 and Fedora 44 images, which Microsoft signed (ADR-0167).
@Suite(.timeLimit(.minutes(1))) struct AuthenticodeTests {
    static func fixture(_ name: String) throws -> Data {
        let url = try #require(Bundle.module.url(forResource: "Fixtures/authenticode/\(name)", withExtension: nil))
        return try Data(contentsOf: url)
    }

    static func testCA() throws -> SecureBootCertificate {
        let der = try fixture("test-ca.der")
        return SecureBootCertificate(
            name: "OSMates Test UEFI CA", sha256: SHA256.hash(data: der).hex, base64: der.base64EncodedString())
    }

    // osslsigncode's digest of the test loader, which signing does not change.
    static let loaderDigest = "7c51420da9d2a4b6b1d9b8f2cc08ce1e89a58de247100d7271a5ef4a2c543192"

    func signers(_ image: Data, trusting: [SecureBootCertificate]? = nil, revoked: [String] = []) throws -> [String] {
        Authenticode.signers(of: image, trusting: try trusting ?? [Self.testCA()], revoked: revoked).map(\.name)
    }

    @Test func aSignedLoaderReachesItsCA() throws {
        #expect(try signers(Self.fixture("signed.efi")) == ["OSMates Test UEFI CA"])
    }

    @Test func aChainThroughTheSignaturesIntermediateReachesItsCA() throws {
        #expect(try signers(Self.fixture("signed-intermediate.efi")) == ["OSMates Test UEFI CA"])
    }

    @Test func anUnsignedLoaderHasNoSigner() throws {
        #expect(try signers(Self.fixture("unsigned.efi")) == [])
    }

    @Test func aLoaderSignedUnderAnotherCAHasNoSigner() throws {
        let database = SecureBoot.virtualizationSignatureDatabase
        #expect(try signers(Self.fixture("signed.efi"), trusting: database) == [])
    }

    @Test func theDigestLeavesOutTheChecksumAndTheTable() throws {
        let signed = try PEImage(Self.fixture("signed.efi"))
        let unsigned = try PEImage(Self.fixture("unsigned.efi"))
        #expect(signed.digest(SHA256.self).hex == Self.loaderDigest)
        #expect(unsigned.digest(SHA256.self).hex == Self.loaderDigest)
        #expect(signed.table != nil && unsigned.table == nil)
    }

    @Test func aChangedProgramHasNoSigner() throws {
        var image = try Self.fixture("signed.efi")
        image[0x210] ^= 0xFF
        #expect(try signers(image) == [])
    }

    @Test func aChangedChecksumKeepsItsSigner() throws {
        var image = try Self.fixture("signed.efi")
        let checksum = try PEImage(image).checksum
        image[checksum] ^= 0xFF
        #expect(try signers(image) == ["OSMates Test UEFI CA"])
    }

    @Test func aChangedSignatureHasNoSigner() throws {
        var image = try Self.fixture("signed.efi")
        let table = try #require(try PEImage(image).table)
        // The signer's RSA signature is the signature's last 256 bytes.
        let length = Int(LittleEndian.read32([UInt8](image[table.lowerBound..<table.lowerBound + 4]), 0))
        image[table.lowerBound + length - 16] ^= 0x01
        #expect(try signers(image) == [])
    }

    @Test func aRevokedLoaderHasNoSigner() throws {
        #expect(try signers(Self.fixture("signed.efi"), revoked: [Self.loaderDigest]) == [])
    }

    @Test(arguments: [
        (
            "debian-13", "1305814eb51c89920a7e3929a2a233a66fb1f780d4818f87aa0650a70bd753dc",
            ["Microsoft Corporation UEFI CA 2011", "Microsoft UEFI CA 2023"]
        ),
        (
            "ubuntu-26.04", "142c46357983cfc15dbe1e9151d812022b6cfc10bcd871c94c388d72970c7881",
            ["Microsoft Corporation UEFI CA 2011"]
        ),
        ("fedora-44", "b133efe85567e402e1aae1fd5ac11ec2f74d82bd4cacbd1a860522092b5b11cb", ["Microsoft UEFI CA 2023"]),
    ])
    func theCatalogsShimsReachMicrosoftsUEFICAs(image: String, digest: String, expected: [String]) throws {
        let table = try Self.fixture("\(image)-shim-certificates.bin")
        let trusted = SecureBoot.virtualizationSignatureDatabase.compactMap(Authenticode.TrustedCertificate.init)
        #expect(trusted.count == 2)
        var reached: [String] = []
        for signature in Authenticode.entries(in: table) {
            let names = try Authenticode.signers(
                of: signature, digest: { _ in SecureBoot.bytes(ofHex: digest) }, trusting: trusted
            ).map(\.name)
            reached += names.filter { !reached.contains($0) }
        }
        #expect(reached.sorted() == expected.sorted())
        #expect(Authenticode.entries(in: table).count == (image == "debian-13" ? 2 : 1))
    }

    @Test func aShimsSignatureOfAnotherDigestDoesNotVerify() throws {
        let table = try Self.fixture("fedora-44-shim-certificates.bin")
        let trusted = SecureBoot.virtualizationSignatureDatabase.compactMap(Authenticode.TrustedCertificate.init)
        let signature = try #require(Authenticode.entries(in: table).first)
        #expect(throws: AuthenticodeError.digestMismatch) {
            try Authenticode.signers(of: signature, digest: { _ in Data(count: 32) }, trusting: trusted)
        }
    }

    @Test func entriesEndAtTheFirstThatIsNotSignedData() throws {
        var table = try Self.fixture("debian-13-shim-certificates.bin")
        #expect(Authenticode.entries(in: table).count == 2)
        // The second entry's revision 1.0.
        let second = (Int(LittleEndian.read32([UInt8](table.prefix(4)), 0)) + 7) & ~7
        table[second + 5] = 0x01
        #expect(Authenticode.entries(in: table).count == 1)
        table[5] = 0x01
        #expect(Authenticode.entries(in: table).isEmpty)
    }

    @Test func atMostEightEntriesAreRead() throws {
        let signature = try #require(Authenticode.entries(in: Self.fixture("fedora-44-shim-certificates.bin")).first)
        var entry = Data()
        entry.append(contentsOf: withUnsafeBytes(of: UInt32(signature.count + 8).littleEndian, Array.init))
        entry.append(contentsOf: [0x00, 0x02, 0x02, 0x00])
        entry.append(signature)
        entry.append(Data(count: (8 - entry.count % 8) % 8))
        let table = Data((0..<10).flatMap { _ in entry })
        #expect(Authenticode.entries(in: table).count == Authenticode.mostEntries)
    }

    @Test func malformedImagesHaveNoSigner() throws {
        let signed = try Self.fixture("signed.efi")
        // Truncated inside the table, inside the headers, and a table past the file.
        #expect(try signers(signed.prefix(signed.count - 1)) == [])
        #expect(try signers(signed.prefix(0x100)) == [])
        var past = signed
        let directory = 0x58 + 112 + 32
        past.replaceSubrange(directory..<directory + 4, with: [0xFF, 0xFF, 0x00, 0x00])
        #expect(throws: AuthenticodeError.self) { try PEImage(past) }
        // More sections than any loader has.
        var sections = signed
        sections.replaceSubrange(0x46..<0x48, with: [0xFF, 0x00])
        #expect(throws: AuthenticodeError.self) { try PEImage(sections) }
        #expect(throws: AuthenticodeError.self) { try PEImage(Data("MZ".utf8)) }
    }

    @Test func aSignatureIsReadWithItsPaddingAndNoMore() throws {
        let table = try Self.fixture("fedora-44-shim-certificates.bin")
        let entry = Data(try #require(Authenticode.entries(in: table).first))
        // The outer SEQUENCE's length takes two bytes.
        let der = entry.prefix(4 + (Int(entry[2]) << 8 | Int(entry[3])))
        #expect(entry.count - der.count == 4)
        #expect(try SignedData(entry).signers.count == 1)
        #expect(try SignedData(der + Data(count: 7)).signers.count == 1)
        #expect(throws: (any Error).self) { try SignedData(der + Data(count: 8)) }
        #expect(throws: (any Error).self) { try SignedData(der.dropLast()) }
        // Lengths past their parent, outside and inside.
        #expect(throws: (any Error).self) { try SignedData(Data([0x30, 0x05, 0x00])) }
        #expect(throws: (any Error).self) { try SignedData(Data([0x30, 0x03, 0x30, 0x05, 0x00, 0x00, 0x00, 0x00])) }
    }

    @Test func theUnpackerNamesASignedLoadersCA() throws {
        let loader = try Self.fixture("signed.efi")
        let disk = SyntheticDisk.linuxDisk(loader: loader)
        let read: EFIBootCheck.Read = { offset, count in disk.subdata(in: Int(offset)..<Int(offset) + count) }
        let found = try ImageUnpacker.bootLoader(size: UInt64(disk.count), read: read, trusting: [Self.testCA()])
        #expect(found.location == "\\EFI\\BOOT\\BOOTAA64.EFI on partition 1 (EFI system)")
        #expect(found.signers == ["OSMates Test UEFI CA"])
        let unsigned = SyntheticDisk.linuxDisk()
        let plain = try ImageUnpacker.bootLoader(size: UInt64(unsigned.count)) { offset, count in
            unsigned.subdata(in: Int(offset)..<Int(offset) + count)
        }
        #expect(plain.signers == [])
    }
}

extension Digest {
    fileprivate var hex: String { map { String(format: "%02x", $0) }.joined() }
}

extension Data {
    fileprivate var hex: String { map { String(format: "%02x", $0) }.joined() }
}
