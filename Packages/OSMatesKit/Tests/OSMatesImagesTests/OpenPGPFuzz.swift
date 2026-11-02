import Foundation
import OSMatesDomain
import OSMatesTesting

@testable import OSMatesImages

// The vendors' signatures as osmatesd checks them against OSMates' pinned keys: Ubuntu's detached signature over
// SHA256SUMS, Fedora's cleartext CHECKSUM and Debian's InRelease, each patched in its armor header, its signed text
// and its signature; and the input itself as a detached signature or a cleartext message. Only what the vendor signed
// passes (ADR-0015, ADR-0103). Key blocks are not fuzzed: only the keys compiled into OSMates reach them.
enum OpenPGPFuzz {
    static func fixture(_ name: String) -> [UInt8] {
        guard let url = Bundle.module.url(forResource: "Fixtures/openpgp/\(name)", withExtension: nil),
            let data = try? Data(contentsOf: url)
        else { fatalError("openpgp: no fixture \(name)") }
        return [UInt8](data)
    }

    // SecKey is immutable once made; the target reads the keys from one thread.
    nonisolated(unsafe) static let keys: [OpenPGP.PublicKey] = {
        let pinned = [VendorKey.ubuntuCloudImages, .fedora44, .debianArchive13, .debianArchive12]
        do {
            return try pinned.flatMap { try OpenPGP.signingKeys(Data($0.armored.utf8), primary: $0.fingerprint) }
        } catch {
            fatalError("openpgp: a pinned key does not read: \(error)")
        }
    }()

    static let sums = fixture("ubuntu-SHA256SUMS")
    static let detached = fixture("ubuntu-SHA256SUMS.gpg")

    struct Cleartext {
        var message: [UInt8]
        // The armor header, the signed text and the signature.
        var regions: [Range<Int>]
        var text: String
    }

    static let cleartexts: [Cleartext] = ["fedora-44-CHECKSUM", "debian-trixie-InRelease"].map { name in
        let message = fixture(name)
        let begin = Array("-----BEGIN PGP SIGNATURE-----".utf8)
        guard let signature = message.indices.first(where: { message[$0...].starts(with: begin) }),
            let blank = message.indices.first(where: { message[$0...].starts(with: [0x0A, 0x0A]) }),
            let (text, _) = try? OpenPGP.splitCleartext(String(decoding: message, as: UTF8.self))
        else { fatalError("openpgp: \(name) is not a cleartext message") }
        return Cleartext(
            message: message, regions: [0..<blank + 2, blank + 2..<signature, signature..<message.count], text: text)
    }

    // A detached signature's armor header, then its body, then the signed list's head.
    static let detachedRegions = [0..<32, 32..<detached.count, detached.count..<detached.count + 1024]

    static let target = FuzzTarget(
        name: "openpgp", maximumSize: 4096,
        words: [0, 1, 2, 0x10, 0x18, 0xFF, 0x0400, 0xFFFF],
        tokens: [
            "-----BEGIN PGP SIGNATURE-----", "-----END PGP SIGNATURE-----", "-----BEGIN PGP SIGNED MESSAGE-----",
            "Hash: SHA256", "\n- ", "\r\n", "\n\n", "=",
        ].map { Array($0.utf8) },
        seeds: seeds
    ) { bytes in
        var input = FuzzInput(bytes)
        let form = input.choice(5)
        switch form {
        case 0:
            var both = detached + sums
            input.patch(&both, regions: detachedRegions)
            let signature = Data(both[..<detached.count])
            let data = Data(both[detached.count...])
            if (try? OpenPGP.verify(detached: signature, of: data, keys: keys)) != nil, data != Data(sums) {
                fatalError("openpgp: a changed list passed Ubuntu's signature")
            }
        case 1, 2:
            let fixture = cleartexts[form - 1]
            var message = fixture.message
            input.patch(&message, regions: fixture.regions)
            check(cleartext: message, signed: [fixture.text])
        case 3:
            _ = try? OpenPGP.verify(detached: Data(input.rest()), of: Data(sums), keys: keys)
        default:
            check(cleartext: input.rest(), signed: cleartexts.map(\.text))
        }
    }

    // A message that passes says exactly what a vendor signed, as splitCleartext normalizes it.
    static func check(cleartext message: [UInt8], signed: [String]) {
        guard let text = try? OpenPGP.verify(cleartext: String(decoding: message, as: UTF8.self), keys: keys) else {
            return
        }
        guard signed.contains(text) else { fatalError("openpgp: a cleartext message passed with other text") }
    }

    static func program(_ form: Int, rest: [UInt8] = []) -> [UInt8] {
        var program = FuzzProgram()
        program.choice(form, of: 5)
        program.rest(rest)
        return program.bytes
    }

    static var seeds: [FuzzSeed] {
        [
            FuzzSeed("ubuntu-detached", program(0)),
            FuzzSeed("fedora-cleartext", program(1)),
            FuzzSeed("debian-inrelease", program(2)),
            FuzzSeed("raw-detached", program(3, rest: detached)),
            FuzzSeed("raw-cleartext", program(4, rest: cleartexts[0].message)),
        ]
    }
}
