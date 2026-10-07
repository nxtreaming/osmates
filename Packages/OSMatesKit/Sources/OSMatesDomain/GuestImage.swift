import Foundation

/// An operating system image that machines can be created from: a vendor's cloud image (ADR-0015).
public struct GuestImage: Codable, Hashable, Sendable, Identifiable {
    /// The name clients use, such as `debian-13`.
    public var id: String
    public var title: String
    /// The file to download.
    public var url: URL
    /// The vendor's checksum file that lists `url`, from the same host.
    public var checksums: URL
    public var digestAlgorithm: DigestAlgorithm
    public var format: ImageFormat

    public init(
        id: String,
        title: String,
        url: URL,
        checksums: URL,
        digestAlgorithm: DigestAlgorithm,
        format: ImageFormat
    ) {
        self.id = id
        self.title = title
        self.url = url
        self.checksums = checksums
        self.digestAlgorithm = digestAlgorithm
        self.format = format
    }

    /// The name of the downloaded file, as the checksum file lists it.
    public var fileName: String { url.lastPathComponent }
}

public enum DigestAlgorithm: String, Codable, Hashable, Sendable {
    case sha256, sha512
}

/// How a downloaded image holds its disk.
public enum ImageFormat: Codable, Hashable, Sendable {
    /// A RAW disk image.
    case raw
    /// An xz-compressed tar archive with a RAW disk image named `member`.
    case tarXZ(member: String)
}

extension GuestImage {
    /// The images OSMates creates machines from (ADR-0015).
    public static let catalog: [GuestImage] = [
        GuestImage(
            id: "debian-13",
            title: "Debian 13 (trixie)",
            url: webURL("https://cloud.debian.org/images/cloud/trixie/latest/debian-13-genericcloud-arm64.tar.xz"),
            checksums: webURL("https://cloud.debian.org/images/cloud/trixie/latest/SHA512SUMS"),
            digestAlgorithm: .sha512,
            format: .tarXZ(member: "disk.raw")
        )
    ]

    /// A URL written in the catalog, where a malformed one is a programming error.
    private static func webURL(_ text: StaticString) -> URL {
        guard let url = URL(string: "\(text)") else { preconditionFailure("\(text) is not a URL") }
        return url
    }
}

/// A digest written as `<algorithm>:<lowercase hex>`, such as `sha512:51dc…`.
public struct FileDigest: Codable, Hashable, Sendable, CustomStringConvertible {
    public var algorithm: DigestAlgorithm
    public var hex: String

    public init(algorithm: DigestAlgorithm, hex: String) {
        self.algorithm = algorithm
        self.hex = hex.lowercased()
    }

    public var description: String { "\(algorithm.rawValue):\(hex)" }

    /// Finds the digest of `fileName` in a checksum file in the `sha256sum`/`sha512sum` format: lines of a hex
    /// digest, a space, a space or `*`, and the file name.
    public static func find(_ fileName: String, in checksums: String, algorithm: DigestAlgorithm) -> FileDigest? {
        let length = algorithm == .sha256 ? 64 : 128
        for line in checksums.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
            guard fields.count == 2 else { continue }
            let rest = fields[1].drop { $0 == " " }
            let name = rest.hasPrefix("*") ? rest.dropFirst() : rest
            let hex = fields[0]
            guard name == fileName, hex.count == length, hex.allSatisfy(\.isHexDigit) else { continue }
            return FileDigest(algorithm: algorithm, hex: String(hex))
        }
        return nil
    }
}
