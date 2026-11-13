import CryptoKit
import Foundation
import OSMatesDomain

// Signs images in a fake registry as `cosign sign --key` does by default from cosign 3: an in-toto statement of the
// manifest's digest in a DSSE envelope, inside a Sigstore bundle v0.3, attached as an OCI 1.1 referrer, or under the
// referrers tag schema's index for a registry without the API (ADR-0197).
public struct FakeImageSigner: Sendable {
    public let privateKey: P256.Signing.PrivateKey

    public init() {
        privateKey = P256.Signing.PrivateKey()
    }

    // As `cosign.pub` holds it.
    public var publicKeyPEM: String {
        privateKey.publicKey.pemRepresentation
    }

    public func key() throws -> ImageSigningKey {
        try ImageSigningKey(pem: publicKeyPEM)
    }

    public static func statement(of digest: OCIDigest, predicateType: String = CosignSignature.predicateType) -> Data {
        Data(
            """
            {"_type":"\(CosignSignature.statementType)","predicate":{},"predicateType":"\(predicateType)",\
            "subject":[{"digest":{"sha256":"\(digest.hex)"}}]}
            """.utf8)
    }

    // A bundle of `payload`, by default the statement of `digest`, signed with this key.
    public func bundle(
        of digest: OCIDigest, payload: Data? = nil, payloadType: String = CosignSignature.payloadType,
        mediaType: String = CosignSignature.bundleMediaType
    ) throws -> Data {
        let payload = payload ?? Self.statement(of: digest)
        let message = CosignSignature.preAuthenticationEncoding(type: payloadType, body: payload)
        let signature = try privateKey.signature(for: message).derRepresentation
        let bundle: [String: Any] = [
            "mediaType": mediaType,
            "verificationMaterial": ["publicKey": ["hint": ""]],
            "dsseEnvelope": [
                "payload": payload.base64EncodedString(), "payloadType": payloadType,
                "signatures": [["sig": signature.base64EncodedString(), "keyid": ""]],
            ],
        ]
        return try JSONSerialization.data(withJSONObject: bundle, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    // Attaches `bundle`, by default this key's signature of the manifest, as cosign's referrer of it; with `tagSchema`,
    // also in the `sha256-<hex>` index a client keeps where the registry has no referrers API. The referrer's digest.
    @discardableResult
    public func sign(
        _ digest: OCIDigest, in repository: String, of registry: FakeOCIRegistry, bundle: Data? = nil,
        tagSchema: Bool = false
    ) throws -> OCIDigest {
        let bundle = try bundle ?? self.bundle(of: digest)
        let empty = Data("{}".utf8)
        registry.putBlob(bundle, in: repository)
        registry.putBlob(empty, in: repository)
        let size = UInt64(registry.manifest(in: repository, digest.description)?.count ?? 0)
        let manifest = try OCIManifest(
            artifactType: CosignSignature.bundleMediaType,
            config: OCIDescriptor(mediaType: OCIMediaType.empty, digest: OCIDigest.of(empty), size: 2),
            layers: [
                OCIDescriptor(
                    mediaType: CosignSignature.bundleMediaType, digest: OCIDigest.of(bundle),
                    size: UInt64(bundle.count))
            ],
            subject: OCIDescriptor(mediaType: OCIMediaType.imageManifest, digest: digest, size: size),
            annotations: [
                "dev.sigstore.bundle.content": "dsse-envelope",
                "dev.sigstore.bundle.predicateType": CosignSignature.predicateType,
            ]
        ).encoded()
        let referrer = OCIDigest.of(manifest)
        registry.putManifest(manifest, mediaType: OCIMediaType.imageManifest, in: repository, as: referrer.description)
        if tagSchema {
            let tag = "sha256-\(digest.hex)"
            var index =
                (registry.manifest(in: repository, tag)).flatMap { try? OCIIndex.decode($0) }
                ?? OCIIndex(manifests: [])
            index.manifests.append(
                OCIDescriptor(
                    mediaType: OCIMediaType.imageManifest, digest: referrer, size: UInt64(manifest.count),
                    artifactType: CosignSignature.bundleMediaType))
            registry.putManifest(try index.encoded(), mediaType: OCIMediaType.imageIndex, in: repository, as: tag)
        }
        return referrer
    }
}
