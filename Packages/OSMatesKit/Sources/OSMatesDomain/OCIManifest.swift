import CryptoKit
import Foundation

// A SHA-256 content digest as the OCI Image Spec writes one: `sha256:` and 64 lower-case hex digits. Other algorithms
// the spec registers are refused, as nothing OSMates pushes uses them (ADR-0186).
public struct OCIDigest: Codable, Hashable, Sendable, Comparable, CustomStringConvertible {
    public let hex: String

    public init?(_ text: some StringProtocol) {
        guard text.hasPrefix("sha256:") else { return nil }
        let hex = String(text.dropFirst("sha256:".count))
        guard hex.isASCIIHex(count: 64, allowingUppercase: false) else { return nil }
        self.hex = hex
    }

    public static func of(_ data: Data) -> OCIDigest {
        OCIDigest(hex: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
    }

    private init(hex: String) {
        self.hex = hex
    }

    public var description: String { "sha256:\(hex)" }

    public init(from decoder: any Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        guard let digest = OCIDigest(text) else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "\(text) is not a digest."))
        }
        self = digest
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }

    public static func < (lhs: OCIDigest, rhs: OCIDigest) -> Bool {
        lhs.hex < rhs.hex
    }
}

// The OCI Image Spec 1.1's media types that a machine image uses.
public enum OCIMediaType {
    public static let imageManifest = "application/vnd.oci.image.manifest.v1+json"
    public static let imageIndex = "application/vnd.oci.image.index.v1+json"
    public static let dockerManifest = "application/vnd.docker.distribution.manifest.v2+json"
    public static let dockerManifestList = "application/vnd.docker.distribution.manifest.list.v2+json"
    // The config of an artifact that has none, as a signature's referrer has (ADR-0197).
    public static let empty = "application/vnd.oci.empty.v1+json"
}

// A content descriptor (OCI Image Spec, descriptor.md).
public struct OCIDescriptor: Codable, Hashable, Sendable {
    public var mediaType: String
    public var digest: OCIDigest
    public var size: UInt64
    public var annotations: [String: String]?
    public var artifactType: String?

    public init(
        mediaType: String, digest: OCIDigest, size: UInt64, annotations: [String: String]? = nil,
        artifactType: String? = nil
    ) {
        self.mediaType = mediaType
        self.digest = digest
        self.size = size
        self.annotations = annotations
        self.artifactType = artifactType
    }
}

// An image manifest (OCI Image Spec, manifest.md), which an artifact gives its `artifactType`.
public struct OCIManifest: Codable, Hashable, Sendable {
    public var schemaVersion: Int
    public var mediaType: String?
    public var artifactType: String?
    public var config: OCIDescriptor
    public var layers: [OCIDescriptor]
    // The manifest this one refers to, as a signature names its image (Image Spec 1.1).
    public var subject: OCIDescriptor?
    public var annotations: [String: String]?

    public init(
        artifactType: String?, config: OCIDescriptor, layers: [OCIDescriptor], subject: OCIDescriptor? = nil,
        annotations: [String: String]? = nil
    ) {
        schemaVersion = 2
        mediaType = OCIMediaType.imageManifest
        self.artifactType = artifactType
        self.config = config
        self.layers = layers
        self.subject = subject
        self.annotations = annotations
    }

    // The bytes pushed, whose SHA-256 is the manifest's digest: keys sorted, so a push of the same template gives the
    // same digest.
    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    public static func decode(_ data: Data) throws -> OCIManifest {
        try JSONDecoder().decode(OCIManifest.self, from: data)
    }
}

// An image index (Image Spec, image-index.md), which the referrers API and its tag schema answer with.
public struct OCIIndex: Codable, Hashable, Sendable {
    public var schemaVersion: Int
    public var mediaType: String?
    public var manifests: [OCIDescriptor]

    public init(manifests: [OCIDescriptor]) {
        schemaVersion = 2
        mediaType = OCIMediaType.imageIndex
        self.manifests = manifests
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    public static func decode(_ data: Data) throws -> OCIIndex {
        try JSONDecoder().decode(OCIIndex.self, from: data)
    }
}

// What a registry answers for a manifest: its bytes, its type and their digest.
public struct FetchedManifest: Hashable, Sendable {
    public var data: Data
    public var mediaType: String?
    public var digest: OCIDigest

    public init(data: Data, mediaType: String?) {
        self.data = data
        self.mediaType = mediaType
        digest = OCIDigest.of(data)
    }
}
