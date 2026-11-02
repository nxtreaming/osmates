import Foundation
import OSMatesTesting

@testable import OSMatesDomain

// A checksum list as osmatesd reads it for a downloaded image, and the checksum the person or an MCP client gives: a
// digest found or taken is its algorithm's length of ASCII hex, lowercase once kept, and a list's URL is https with a
// host and no user (ADR-0090, ADR-0103).
enum ImageChecksumFuzz {
    static let images = [
        "os.qcow2", "debian-13-genericcloud-arm64.qcow2", "Fedora-Cloud-Base-Generic-44-1.7.aarch64.qcow2",
        "ubuntu-26.04-server-cloudimg-arm64.img",
    ]

    static let target = FuzzTarget(
        name: "image-checksums", maximumSize: 8192,
        tokens: [
            "SHA256 (", "SHA512 (", ") = ", "sha256:", "sha512:", "https://", "  ", " *", "\n", "#", "os.qcow2",
            "\u{FF10}", "\u{FF19}", "\u{FF21}", "\u{FF26}", "\u{FF41}", "\u{FF46}",
        ].map { Array($0.utf8) },
        seeds: seeds
    ) { bytes in
        var input = FuzzInput(bytes)
        let selector = input.byte()
        let algorithm: DigestAlgorithm = selector & 1 == 0 ? .sha256 : .sha512
        let named = selector & 2 != 0
        let name = images[Int(selector >> 2) % images.count]
        let text = String(decoding: input.rest(), as: UTF8.self)
        guard let image = URL(string: "https://mirror.example/a/\(name)"),
            let list = URL(string: "https://mirror.example/a/" + (named ? "\(name).sha256" : "SHA256SUMS"))
        else { fatalError("image-checksums: the image's URL") }
        check(ImageChecksum.digest(of: image, in: text, list: list))
        check(FileDigest.find(name, in: text, algorithm: algorithm, acceptingDigestAlone: named))
        guard let parsed = try? ImageChecksum(parsing: text) else { return }
        switch parsed {
        case .digest(let digest):
            check(digest)
        case .list(let url):
            guard url.scheme?.lowercased() == "https", url.host()?.isEmpty == false, url.user() == nil,
                url.password() == nil
            else { fatalError("image-checksums: a list's URL that is not https with a host and no user") }
        }
    }

    static func check(_ digest: FileDigest?) {
        guard let digest else { return }
        let length = digest.algorithm == .sha256 ? 64 : 128
        guard digest.hex.utf8.count == length,
            digest.hex.utf8.allSatisfy({ (0x30...0x39).contains($0) || (0x61...0x66).contains($0) })
        else { fatalError("image-checksums: a digest that is not \(length) lowercase ASCII hex digits") }
    }

    static func program(_ selector: UInt8, _ text: String) -> [UInt8] {
        [selector] + Array(text.utf8)
    }

    static var seeds: [FuzzSeed] {
        let sha256 = String(repeating: "0a", count: 32)
        let sha512 = String(repeating: "Fe", count: 64)
        return [
            FuzzSeed("sha256sum", program(0, "\(sha256)  os.qcow2\n\(sha256)  other.img\n")),
            FuzzSeed("bsd", program(4, "# a comment\nSHA256 (debian-13-genericcloud-arm64.qcow2) = \(sha256)\n")),
            FuzzSeed("digest-alone", program(3, "\(sha512)\n")),
            FuzzSeed("sha512", program(1, "\(sha512) *os.qcow2\n")),
            FuzzSeed("person", program(0, "sha256:\(sha256.uppercased())")),
            FuzzSeed("url", program(0, "https://mirror.example/a/SHA256SUMS")),
        ]
    }
}
