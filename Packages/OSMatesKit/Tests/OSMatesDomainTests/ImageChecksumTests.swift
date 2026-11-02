import Foundation
import Testing

@testable import OSMatesDomain

// A download's checksum: a digest, or the https URL of a checksum file in the forms vendors publish (ADR-0090).
@Suite struct ImageChecksumTests {
    static let sha256 = String(repeating: "ab", count: 32)
    static let sha512 = String(repeating: "cd", count: 64)

    @Test func parsesDigestsAndChecksumFileURLs() throws {
        #expect(
            try ImageChecksum(parsing: "sha256:\(Self.sha256)")
                == .digest(FileDigest(algorithm: .sha256, hex: Self.sha256)))
        #expect(
            try ImageChecksum(parsing: "SHA512:\(Self.sha512.uppercased())")
                == .digest(FileDigest(algorithm: .sha512, hex: Self.sha512)))
        #expect(try ImageChecksum(parsing: Self.sha256) == .digest(FileDigest(algorithm: .sha256, hex: Self.sha256)))
        #expect(try ImageChecksum(parsing: Self.sha512) == .digest(FileDigest(algorithm: .sha512, hex: Self.sha512)))
        let list = try ImageChecksum(parsing: "https://cloud.debian.org/images/SHA512SUMS")
        #expect(list == .list(try #require(URL(string: "https://cloud.debian.org/images/SHA512SUMS"))))
    }

    @Test(arguments: [
        String(repeating: "a", count: 40), String(repeating: "a", count: 32), "sha256:abc", "http://example.com/SUMS",
        "https://me:pw@example.com/SUMS", "sha1:" + String(repeating: "a", count: 40),
    ])
    func refusesWeakOrMalformedChecksums(text: String) {
        #expect(throws: MachineRequestProblem.Reason.checksumInvalid) { try ImageChecksum(parsing: text) }
    }

    @Test func findsTheDigestInEachVendorsForm() throws {
        let image = try #require(URL(string: "https://mirror.example/a/os.qcow2"))
        let gnu = "\(Self.sha256)  os.qcow2\n\(String(repeating: "1", count: 64))  other.img\n"
        let bsd = "# comment\nSHA256 (os.qcow2) = \(Self.sha256)\n"
        let alone = "\(Self.sha512)\n"
        let list = try #require(URL(string: "https://mirror.example/a/SHA256SUMS"))
        let named = try #require(URL(string: "https://mirror.example/a/os.qcow2.sha512"))
        #expect(
            ImageChecksum.digest(of: image, in: gnu, list: list) == FileDigest(algorithm: .sha256, hex: Self.sha256))
        #expect(
            ImageChecksum.digest(of: image, in: bsd, list: list) == FileDigest(algorithm: .sha256, hex: Self.sha256))
        #expect(
            ImageChecksum.digest(of: image, in: alone, list: named) == FileDigest(algorithm: .sha512, hex: Self.sha512))
        #expect(
            ImageChecksum.digest(of: image, in: alone, list: list) == nil, "a lone digest in SHA256SUMS is no file's")
    }

    // Character.isHexDigit takes U+FF10 to U+FF19 and the fullwidth A to F; a digest is ASCII.
    @Test func refusesFullwidthDigits() throws {
        let image = try #require(URL(string: "https://mirror.example/a/os.qcow2"))
        let list = try #require(URL(string: "https://mirror.example/a/SHA256SUMS"))
        let fullwidth = "\u{FF10}" + Self.sha256.dropFirst()
        #expect(ImageChecksum.digest(of: image, in: "\(fullwidth)  os.qcow2\n", list: list) == nil)
        #expect(ImageChecksum.digest(of: image, in: "SHA256 (os.qcow2) = \(fullwidth)\n", list: list) == nil)
        let digits = String(repeating: "\u{FF11}", count: 64)
        #expect(throws: MachineRequestProblem.Reason.checksumInvalid) { try ImageChecksum(parsing: "sha256:\(digits)") }
        #expect(throws: MachineRequestProblem.Reason.checksumInvalid) { try ImageChecksum(parsing: digits) }
        #expect(!FileDigest(algorithm: .sha256, hex: digits).isWellFormed)
        #expect(
            ImageChecksum.digest(of: image, in: "\(Self.sha256.uppercased())  os.qcow2\n", list: list)
                == FileDigest(algorithm: .sha256, hex: Self.sha256))
    }

    @Test func offersCandidatesBesideTheImageWithoutItsQuery() throws {
        let image = try #require(URL(string: "https://mirror.example/a/os.qcow2?sig=1"))
        #expect(
            ImageChecksum.candidates(beside: image).map(\.absoluteString) == [
                "https://mirror.example/a/os.qcow2.sha256", "https://mirror.example/a/os.qcow2.sha512",
                "https://mirror.example/a/os.qcow2.SHA256SUM", "https://mirror.example/a/SHA256SUMS",
                "https://mirror.example/a/SHA512SUMS", "https://mirror.example/a/CHECKSUM",
            ])
    }

    @Test func showsURLsWithoutQueryAndFragment() throws {
        let url = try #require(URL(string: "https://s3.example/b/os.img?X-Amz-Credential=k&X-Amz-Signature=s#x"))
        #expect(ImageURL.shown(url) == "https://s3.example/b/os.img")
    }

    @Test func classifiesWhatImageNames() throws {
        #expect(try ImageReference("debian-13") == .catalog("debian-13"))
        #expect(try ImageReference("./alpine.qcow2") == .path("./alpine.qcow2"))
        #expect(try ImageReference("~/Downloads/alpine.qcow2") == .path("~/Downloads/alpine.qcow2"))
        #expect(
            try ImageReference("https://dl.example/a.qcow2")
                == .url(try #require(URL(string: "https://dl.example/a.qcow2"))))
    }
}
