import CryptoKit
import Foundation
import OSMatesTesting

@testable import OSMatesDomain

// A registry's referrer manifest and cosign bundle, as a pull checks them against the organization's key (ADR-0197).
// A bundle verifies only by the one named key, and only for the image its statement names.
enum ImageSignatureFuzz {
    static let image = OCIDigest.of(Data("image-signature".utf8))
    // A key of this test alone, so the seeds hold a signature that verifies.
    static let privateKey = try? P256.Signing.PrivateKey(
        rawRepresentation: Data(
            [
                0xf9, 0x8c, 0x07, 0xe1, 0x7b, 0x21, 0x4a, 0x7c, 0xe0, 0x9f, 0x09, 0xa5, 0xcd, 0xa6, 0x52, 0xcb,
                0x1c, 0x8f, 0x88, 0xd7, 0x61, 0x58, 0x67, 0x1d, 0x69, 0x11, 0x94, 0x9c, 0xe7, 0xe1, 0x26, 0xb2,
            ]))
    static let key = privateKey.flatMap { try? ImageSigningKey(pem: $0.publicKey.pemRepresentation) }

    static let target = FuzzTarget(
        name: "image-signature", maximumSize: 65536,
        tokens: [
            CosignSignature.bundleMediaType, CosignSignature.predicateType, CosignSignature.payloadType,
            CosignSignature.statementType, "\"dsseEnvelope\":", "\"signatures\":[", "\"sig\":", "\"subject\":",
            "\"sha256\":\"\(image.hex)\"", image.description, OCIMediaType.empty,
        ].map { Array($0.utf8) },
        seeds: seeds
    ) { bytes in
        var input = FuzzInput(bytes)
        let referrer = Data(input.bytes(upTo: Int(UInt16.max)))
        let bundle = Data(input.rest())
        if let manifest = try? OCIManifest.decode(referrer),
            let layer = try? CosignSignature.bundleLayer(of: manifest, subject: image),
            layer.size > UInt64(CosignSignature.largestBundle) || manifest.subject?.digest != image
        {
            fatalError("image-signature: a referrer that is not the image's bundle")
        }
        let keys = key.map { [$0] } ?? []
        if let signer = try? CosignSignature.verify(bundle, of: image, with: keys), !keys.contains(signer) {
            fatalError("image-signature: a signer the organization doesn't name")
        }
    }

    static var seeds: [FuzzSeed] {
        func seed(_ label: String, statement: Data) -> FuzzSeed {
            let message = CosignSignature.preAuthenticationEncoding(type: CosignSignature.payloadType, body: statement)
            let signature = (try? privateKey?.signature(for: message).derRepresentation) ?? Data()
            let bundle = Data(
                """
                {"dsseEnvelope":{"payload":"\(statement.base64EncodedString())",\
                "payloadType":"\(CosignSignature.payloadType)",\
                "signatures":[{"keyid":"","sig":"\(signature.base64EncodedString())"}]},\
                "mediaType":"\(CosignSignature.bundleMediaType)","verificationMaterial":{"publicKey":{"hint":""}}}
                """.utf8)
            let empty = Data("{}".utf8)
            let manifest = OCIManifest(
                artifactType: CosignSignature.bundleMediaType,
                config: OCIDescriptor(mediaType: OCIMediaType.empty, digest: OCIDigest.of(empty), size: 2),
                layers: [
                    OCIDescriptor(
                        mediaType: CosignSignature.bundleMediaType, digest: OCIDigest.of(bundle),
                        size: UInt64(bundle.count))
                ],
                subject: OCIDescriptor(mediaType: OCIMediaType.imageManifest, digest: image, size: 512))
            var program = FuzzProgram()
            program.bytes(Array((try? manifest.encoded()) ?? Data()))
            program.rest(Array(bundle))
            return FuzzSeed(label, program.bytes)
        }
        return [
            seed("signed", statement: FakeImageSigner.statement(of: image)),
            seed("other-image", statement: FakeImageSigner.statement(of: OCIDigest.of(Data("other".utf8)))),
            FuzzSeed("empty", []),
        ]
    }
}
