import CryptoKit
import Foundation
import OSMatesTesting

@testable import OSMatesDomain
@testable import OSMatesImages

// A loader's Authenticode signatures as the unpacker checks them: the test loaders signed under the test CA, directly
// and through an intermediate, and the unsigned one, their headers, certificate tables and programs mutated; and
// Debian's dual-signed shim's certificate table against Microsoft's UEFI CAs, with its digest. A loader that reaches
// the CA holds the program the CA's signer signed (ADR-0103, ADR-0167).
enum AuthenticodeFuzz {
    static func fixture(_ name: String) -> [UInt8] {
        guard let url = Bundle.module.url(forResource: "Fixtures/authenticode/\(name)", withExtension: nil),
            let data = try? Data(contentsOf: url)
        else { fatalError("authenticode: no fixture \(name)") }
        return [UInt8](data)
    }

    static let testCA: SecureBootCertificate = {
        let der = Data(fixture("test-ca.der"))
        return SecureBootCertificate(name: "OSMates Test UEFI CA", sha256: "", base64: der.base64EncodedString())
    }()

    static let signedDigest = SecureBoot.bytes(
        ofHex: "7c51420da9d2a4b6b1d9b8f2cc08ce1e89a58de247100d7271a5ef4a2c543192")
    static let debianDigest = SecureBoot.bytes(
        ofHex: "1305814eb51c89920a7e3929a2a233a66fb1f780d4818f87aa0650a70bd753dc")

    struct Built {
        var bytes: [UInt8]
        var regions: [Range<Int>]
    }

    // A loader's DOS and PE headers, its section table, its program, its certificate table's first entry header and the
    // PKCS#7 in three parts.
    static func loader(_ name: String) -> Built {
        let bytes = fixture(name)
        guard bytes.count > 0x400 else { return Built(bytes: bytes, regions: [0..<0x80, 0x80..<0x200, 0x200..<0x400]) }
        let table = 0x400
        let third = (bytes.count - table - 8) / 3
        return Built(
            bytes: bytes,
            regions: [
                0..<0x80, 0x80..<0x200, 0x200..<0x400, table..<table + 8, table + 8..<table + 8 + third,
                table + 8 + third..<table + 8 + 2 * third, table + 8 + 2 * third..<bytes.count,
            ])
    }

    static let built: [Built] = {
        let table = fixture("debian-13-shim-certificates.bin")
        let first = Int(LittleEndian.read32(table, 0))
        let second = (first + 7) & ~7
        return [loader("signed.efi"), loader("signed-intermediate.efi"), loader("unsigned.efi")] + [
            Built(
                bytes: table,
                regions: [0..<8, 8..<512, 512..<first, second..<second + 8, second + 8..<second + 512])
        ]
    }()

    static let microsoft = SecureBoot.virtualizationSignatureDatabase.compactMap(
        Authenticode.TrustedCertificate.init)

    static let target = FuzzTarget(
        name: "authenticode", maximumSize: 4096,
        words: [0, 1, 2, 4, 8, 0x0200, 0x0002, 0x20B, 0x10B, 0xAA64, 0x82, 0x84, UInt64(UInt32.max)],
        tokens: [
            [0x30, 0x82], [0x30, 0x84], [0xA0, 0x82], [0x06, 0x09], [0x31, 0x82], [0x04, 0x20],
            Array("MZ".utf8), Array("PE\u{0}\u{0}".utf8),
        ],
        seeds: seeds
    ) { bytes in
        var input = FuzzInput(bytes)
        let index = input.choice(built.count)
        var made = built[index].bytes
        input.patch(&made, regions: built[index].regions)
        guard index < 3 else {
            for signature in Authenticode.entries(in: Data(made)) {
                _ = try? Authenticode.signers(of: signature, digest: { _ in debianDigest }, trusting: microsoft)
            }
            return
        }
        let image = Data(made)
        let signers = Authenticode.signers(of: image, trusting: [testCA], revoked: [])
        guard !signers.isEmpty else { return }
        guard let pe = try? PEImage(image), pe.digest(SHA256.self) == signedDigest else {
            fatalError("authenticode: a changed program reached the test CA")
        }
    }

    static func program(_ index: Int, _ patches: [(Int, Int, [UInt8])] = []) -> [UInt8] {
        var program = FuzzProgram()
        program.choice(index, of: built.count)
        for (region, offset, bytes) in patches {
            program.patch(region: region, of: built[index].regions.count, offset: offset, bytes)
        }
        return program.bytes
    }

    // Each whole; a certificate table entry of revision 1.0; a section past the file; a DER length past its parent.
    static var seeds: [FuzzSeed] {
        [
            FuzzSeed("signed", program(0)),
            FuzzSeed("intermediate", program(1)),
            FuzzSeed("unsigned", program(2)),
            FuzzSeed("debian-table", program(3)),
            FuzzSeed("revision", program(0, [(3, 4, [0x00, 0x01])])),
            FuzzSeed("section-past", program(0, [(1, 0x148 + 20 - 0x80, [0xFF, 0xFF, 0x00, 0x00])])),
            FuzzSeed("der-length", program(0, [(4, 2, [0xFF, 0xFF])])),
        ]
    }
}
