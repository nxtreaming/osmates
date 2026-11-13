import CryptoKit
import Foundation
import OSMatesTesting
import Testing

@testable import OSMatesDomain

// ADR-0197: a cosign bundle verifies only by a named key, over DSSE's encoding, and only for the image it names.
@Suite struct ImageSignatureTests {
    let signer = FakeImageSigner()
    let image = OCIDigest.of(Data("manifest".utf8))

    // The DSSE spec's own vector (protocol.md, "Test vectors").
    @Test func theEncodingIsDSSEs() {
        let encoded = CosignSignature.preAuthenticationEncoding(
            type: "http://example.com/HelloWorld", body: Data("hello world".utf8))
        #expect(String(decoding: encoded, as: UTF8.self) == "DSSEv1 29 http://example.com/HelloWorld 11 hello world")
    }

    @Test func aBundleByANamedKeyOfThisImageVerifies() throws {
        let key = try signer.key()
        let other = try FakeImageSigner().key()
        let verified = try CosignSignature.verify(try signer.bundle(of: image), of: image, with: [other, key])
        #expect(verified == key)
    }

    @Test func aBundleByAnotherKeyDoesNot() throws {
        let other = try FakeImageSigner().key()
        #expect(throws: ImageSignatureFailure.notByANamedKey) {
            try CosignSignature.verify(try signer.bundle(of: image), of: image, with: [other])
        }
        #expect(throws: ImageSignatureFailure.notByANamedKey) {
            try CosignSignature.verify(try signer.bundle(of: image), of: image, with: [])
        }
    }

    @Test func aSignatureOfAnotherImageDoesNot() throws {
        let bundle = try signer.bundle(of: OCIDigest.of(Data("another".utf8)))
        #expect(throws: ImageSignatureFailure.otherSubject) {
            try CosignSignature.verify(bundle, of: image, with: [try signer.key()])
        }
    }

    // The signature is over the type too, so a changed type or body fails as another key's would.
    @Test func aChangedEnvelopeDoesNotVerify() throws {
        let bundle = try signer.bundle(of: image)
        var object = try #require(try JSONSerialization.jsonObject(with: bundle) as? [String: Any])
        var envelope = try #require(object["dsseEnvelope"] as? [String: Any])
        envelope["payload"] = FakeImageSigner.statement(of: OCIDigest.of(Data("x".utf8))).base64EncodedString()
        object["dsseEnvelope"] = envelope
        let changed = try JSONSerialization.data(withJSONObject: object)
        #expect(throws: ImageSignatureFailure.notByANamedKey) {
            try CosignSignature.verify(changed, of: image, with: [try signer.key()])
        }
    }

    @Test func anAttestationOrAnotherBundleIsNotASignature() throws {
        let key = try signer.key()
        let attestation = try signer.bundle(
            of: image,
            payload: FakeImageSigner.statement(of: image, predicateType: "https://slsa.dev/provenance/v1"))
        #expect(throws: ImageSignatureFailure.self) { try CosignSignature.verify(attestation, of: image, with: [key]) }
        let raw = try signer.bundle(of: image, payloadType: "application/octet-stream")
        #expect(throws: ImageSignatureFailure.self) { try CosignSignature.verify(raw, of: image, with: [key]) }
        let old = try signer.bundle(of: image, mediaType: "application/vnd.dev.sigstore.bundle+json;version=0.1")
        #expect(throws: ImageSignatureFailure.self) { try CosignSignature.verify(old, of: image, with: [key]) }
        #expect(throws: ImageSignatureFailure.self) {
            try CosignSignature.verify(Data("{}".utf8), of: image, with: [key])
        }
    }

    @Test func aReferrerMustNameTheImage() throws {
        let bundle = OCIDescriptor(
            mediaType: CosignSignature.bundleMediaType, digest: OCIDigest.of(Data("b".utf8)), size: 1)
        let empty = OCIDescriptor(mediaType: OCIMediaType.empty, digest: OCIDigest.of(Data("{}".utf8)), size: 2)
        func referrer(_ subject: OCIDigest) -> OCIManifest {
            OCIManifest(
                artifactType: CosignSignature.bundleMediaType, config: empty, layers: [bundle],
                subject: OCIDescriptor(mediaType: OCIMediaType.imageManifest, digest: subject, size: 9))
        }
        #expect(try CosignSignature.bundleLayer(of: referrer(image), subject: image) == bundle)
        #expect(throws: ImageSignatureFailure.otherSubject) {
            try CosignSignature.bundleLayer(of: referrer(OCIDigest.of(Data("x".utf8))), subject: image)
        }
    }

    // A profile's string may be indented; the ID is the key's SubjectPublicKeyInfo's SHA-256.
    @Test func aKeyReadsFromIndentedPEM() throws {
        let indented = signer.publicKeyPEM.split(separator: "\n").map { "        \($0)" }.joined(separator: "\r\n")
        let key = try ImageSigningKey(pem: indented)
        #expect(key == (try signer.key()))
        let spki = signer.privateKey.publicKey.derRepresentation
        #expect(key.id == SHA256.hash(data: spki).map { String(format: "%02x", $0) }.joined())
        #expect(key.shortID == "sha256:\(key.id.prefix(12))")
    }

    @Test func onlyAP256PublicKeyIsAKey() throws {
        #expect(throws: ImageSigningKeyError.notAPublicKey) { try ImageSigningKey(pem: "ssh-ed25519 AAAA") }
        let p384 = P384.Signing.PrivateKey().publicKey.pemRepresentation
        #expect(throws: ImageSigningKeyError.notP256) { try ImageSigningKey(pem: p384) }
        let roundTrip = try JSONDecoder().decode(
            ImageSigningKey.self, from: try JSONEncoder().encode(try signer.key()))
        #expect(roundTrip == (try signer.key()))
    }
}
