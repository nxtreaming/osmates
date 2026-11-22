import CryptoKit
import Foundation

// A key an organization signs its images with: an ECDSA P-256 public key in PEM, as `cosign generate-key-pair` writes
// `cosign.pub`. Its ID is the SHA-256 of its SubjectPublicKeyInfo, in hex (ADR-0197).
public struct ImageSigningKey: Codable, Hashable, Sendable, CustomStringConvertible {
    public let pem: String
    public let id: String

    // A profile's string may indent its lines or end them with CR LF.
    public init(pem text: String) throws(ImageSigningKeyError) {
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        let pem = lines.filter { !$0.isEmpty }.joined(separator: "\n")
        guard pem.hasPrefix("-----BEGIN PUBLIC KEY-----") else { throw .notAPublicKey }
        let key: P256.Signing.PublicKey
        do {
            key = try P256.Signing.PublicKey(pemRepresentation: pem)
        } catch {
            throw .notP256
        }
        self.pem = pem
        id = SHA256.hash(data: key.derRepresentation).map { String(format: "%02x", $0) }.joined()
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        do {
            try self.init(pem: try container.decode(String.self, forKey: .pem))
        } catch let error as ImageSigningKeyError {
            throw DecodingError.dataCorruptedError(
                forKey: .pem, in: container, debugDescription: error.description)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(pem, forKey: .pem)
        try container.encode(id, forKey: .id)
    }

    enum CodingKeys: String, CodingKey {
        case pem, id
    }

    // As `template list --remote` shows it.
    public var shortID: String { "sha256:\(id.prefix(12))" }

    public var description: String { shortID }

    var publicKey: P256.Signing.PublicKey? {
        try? P256.Signing.PublicKey(pemRepresentation: pem)
    }
}

public enum ImageSigningKeyError: Error, Hashable, Sendable, CustomStringConvertible {
    case notAPublicKey
    case notP256

    public var description: String {
        switch self {
        case .notAPublicKey: "it is not a PEM public key, which starts with -----BEGIN PUBLIC KEY-----"
        case .notP256: "it is not an ECDSA P-256 key, which cosign generate-key-pair makes"
        }
    }
}

// An image's signature as cosign 3 attaches it by default: a Sigstore bundle (v0.3) whose DSSE envelope holds an
// in-toto Statement v1 with the predicate type `https://sigstore.dev/cosign/sign/v1` and the image manifest's digest as
// its subject, pushed as an OCI 1.1 referrer of the manifest. Only verification against the organization's keys is
// here: the signature over DSSE's pre-authentication encoding, then the statement. A transparency log's entry is not
// read; the keys alone are trusted (ADR-0197).
//
// Specs: sigstore/protobuf-specs `sigstore_bundle.proto`; DSSE v1 `protocol.md` (secure-systems-lab/dsse); in-toto
// attestation `spec/v1/statement.md`; cosign `specs/BUNDLE_SPEC.md`; OCI Distribution Spec 1.1, "Listing Referrers".
public enum CosignSignature {
    public static let bundleMediaType = "application/vnd.dev.sigstore.bundle.v0.3+json"
    // The bundle's own `mediaType`: v0.3's, or v0.2's and v0.3's older form, whose envelopes are the same.
    static let bundleMediaTypes: Set<String> = [
        bundleMediaType, "application/vnd.dev.sigstore.bundle+json;version=0.3",
        "application/vnd.dev.sigstore.bundle+json;version=0.2",
    ]
    public static let predicateType = "https://sigstore.dev/cosign/sign/v1"
    public static let payloadType = "application/vnd.in-toto+json"
    public static let statementType = "https://in-toto.io/Statement/v1"
    // A key-signed bundle is a few KiB; one with a certificate chain and log entries stays well under this.
    public static let largestBundle = 256 << 10
    // The referrers read for one image, newest first as a registry lists them.
    public static let mostReferrers = 16
    // A signature's referrer manifest is a few hundred bytes.
    public static let largestReferrer = 64 << 10
    static let mostSignatures = 8

    // The bundle layer of a referrer's manifest, which must name the image as its subject.
    public static func bundleLayer(of manifest: OCIManifest, subject: OCIDigest) throws(ImageSignatureFailure)
        -> OCIDescriptor
    {
        guard manifest.artifactType == bundleMediaType || manifest.config.mediaType == bundleMediaType else {
            throw .unreadable("its referrer is not a Sigstore bundle")
        }
        guard manifest.subject?.digest == subject else { throw .otherSubject }
        guard let layer = manifest.layers.first(where: { $0.mediaType == bundleMediaType }),
            layer.size <= UInt64(largestBundle)
        else { throw .unreadable("its referrer holds no bundle of at most \(largestBundle) bytes") }
        return layer
    }

    // The named key whose signature over the bundle's statement holds and whose statement names `manifest`.
    public static func verify(_ bundle: Data, of manifest: OCIDigest, with keys: [ImageSigningKey])
        throws(ImageSignatureFailure) -> ImageSigningKey
    {
        guard bundle.count <= largestBundle, let decoded = try? JSONDecoder().decode(Bundle.self, from: bundle)
        else { throw .unreadable("its bundle is not Sigstore's JSON") }
        guard bundleMediaTypes.contains(decoded.mediaType) else {
            throw .unreadable("its bundle is of a version OSMates doesn't read")
        }
        guard let envelope = decoded.dsseEnvelope else {
            throw .unreadable("its bundle holds no DSSE envelope")
        }
        guard envelope.payloadType == payloadType, let payload = base64(envelope.payload) else {
            throw .unreadable("its envelope holds no in-toto statement")
        }
        guard (1...mostSignatures).contains(envelope.signatures.count) else {
            throw .unreadable("its envelope holds \(envelope.signatures.count) signatures")
        }
        let message = preAuthenticationEncoding(type: envelope.payloadType, body: payload)
        let signer = keys.first { key in
            guard let publicKey = key.publicKey else { return false }
            return envelope.signatures.contains { signature in
                guard let bytes = base64(signature.sig) else { return false }
                return ecdsaSignatures(bytes).contains { publicKey.isValidSignature($0, for: message) }
            }
        }
        guard let signer else { throw .notByANamedKey }
        guard let statement = try? JSONDecoder().decode(Statement.self, from: payload),
            statement.type == statementType, statement.predicateType == predicateType
        else { throw .unreadable("its statement is not cosign's signature of an image") }
        guard statement.subject.contains(where: { $0.digest["sha256"] == manifest.hex }) else { throw .otherSubject }
        return signer
    }

    // DSSE's PAE: "DSSEv1" SP LEN(type) SP type SP LEN(body) SP body, each LEN the byte count in ASCII decimal.
    public static func preAuthenticationEncoding(type: String, body: Data) -> Data {
        var message = Data("DSSEv1 \(type.utf8.count) \(type) \(body.count) ".utf8)
        message.append(body)
        return message
    }

    // DER, as cosign writes it, or the raw r and s some signers give.
    private static func ecdsaSignatures(_ bytes: Data) -> [P256.Signing.ECDSASignature] {
        [
            try? P256.Signing.ECDSASignature(derRepresentation: bytes),
            bytes.count == 64 ? (try? P256.Signing.ECDSASignature(rawRepresentation: bytes)) : nil,
        ].compactMap(\.self)
    }

    // Protobuf's JSON form writes bytes in standard base64, and reads the URL-safe form too.
    private static func base64(_ text: String) -> Data? {
        if let data = Data(base64Encoded: text) { return data }
        var standard = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        standard += String(repeating: "=", count: (4 - standard.count % 4) % 4)
        return Data(base64Encoded: standard)
    }

    struct Bundle: Decodable {
        var mediaType: String
        var dsseEnvelope: Envelope?
    }

    struct Envelope: Decodable {
        var payload: String
        var payloadType: String
        var signatures: [Signature]
    }

    struct Signature: Decodable {
        var sig: String
    }

    struct Statement: Decodable {
        struct Subject: Decodable {
            var digest: [String: String]
        }

        var type: String
        var subject: [Subject]
        var predicateType: String

        enum CodingKeys: String, CodingKey {
            case type = "_type"
            case subject, predicateType
        }
    }
}

public enum ImageSignatureFailure: Error, Hashable, Sendable, CustomStringConvertible {
    case unreadable(String)
    case notByANamedKey
    // A signature of another image, which a registry may list beside this one.
    case otherSubject

    public var description: String {
        switch self {
        case .unreadable(let reason): reason
        case .notByANamedKey: "no signature is by a key your organization names"
        case .otherSubject: "its signature is of another image"
        }
    }
}

// What a pull or a listing found of an image's signatures, checked against the organization's keys.
public struct ImageSignatureStatus: Codable, Hashable, Sendable {
    public enum State: String, Codable, Hashable, Sendable, CaseIterable {
        case verified
        // No cosign bundle is attached to it.
        case unsigned
        // Bundles are attached, and none holds a signature of it by a named key.
        case invalid
    }

    public var state: State
    // The signing key's ID, when verified.
    public var key: String?
    // Why the bundles found don't verify: the first one's failure.
    public var reason: String?

    public init(state: State, key: String? = nil, reason: String? = nil) {
        self.state = state
        self.key = key
        self.reason = reason
    }

    public static func verified(by key: ImageSigningKey) -> ImageSignatureStatus {
        ImageSignatureStatus(state: .verified, key: key.id)
    }

    public static let unsigned = ImageSignatureStatus(state: .unsigned)

    public static func invalid(_ failure: ImageSignatureFailure) -> ImageSignatureStatus {
        ImageSignatureStatus(state: .invalid, reason: failure.description)
    }
}
