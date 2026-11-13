import CryptoKit
import Foundation
import OSMatesApplication
import Synchronization

// Software P-256 keys behind the Secure Enclave's port. A key's data is its raw representation sealed under this fake's
// own key, so that, as with a real Secure Enclave, another Mac's (another fake's) cannot use it.
public final class FakeSecureEnclave: SecureEnclaveKeys, Sendable {
    private enum Kind: UInt8 {
        case signing = 1
        case agreement = 2
    }

    private let device = SymmetricKey(size: .bits256)
    private let state = Mutex((made: 0, signatures: 0, unavailable: false))

    public init() {}

    public var made: Int { state.withLock { $0.made } }
    public var signatures: Int { state.withLock { $0.signatures } }

    // A Mac without its Secure Enclave, from now on.
    public func makeUnavailable() {
        state.withLock { $0.unavailable = true }
    }

    public func makeSigningKey() throws -> EnclaveKey {
        try available()
        let key = P256.Signing.PrivateKey()
        state.withLock { $0.made += 1 }
        return EnclaveKey(data: try wrap(key.rawRepresentation, .signing), publicKey: key.publicKey.x963Representation)
    }

    public func signature(for message: Data, with key: Data) throws -> Data {
        try available()
        let privateKey = try P256.Signing.PrivateKey(rawRepresentation: try unwrap(key, .signing))
        state.withLock { $0.signatures += 1 }
        return try privateKey.signature(for: message).derRepresentation
    }

    public func makeAgreementKey() throws -> EnclaveKey {
        try available()
        let key = P256.KeyAgreement.PrivateKey()
        state.withLock { $0.made += 1 }
        return EnclaveKey(
            data: try wrap(key.rawRepresentation, .agreement), publicKey: key.publicKey.x963Representation)
    }

    public func derivedKey(of key: Data, with peer: Data, salt: Data, info: Data) throws -> SymmetricKey {
        try available()
        let privateKey = try P256.KeyAgreement.PrivateKey(rawRepresentation: try unwrap(key, .agreement))
        let secret = try privateKey.sharedSecretFromKeyAgreement(
            with: P256.KeyAgreement.PublicKey(x963Representation: peer))
        return secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: salt, sharedInfo: info, outputByteCount: 32)
    }

    private func wrap(_ raw: Data, _ kind: Kind) throws -> Data {
        guard let sealed = try AES.GCM.seal(raw, using: device, authenticating: Data([kind.rawValue])).combined else {
            throw EnclaveKeyError.unusable("the fake did not seal the key")
        }
        return sealed
    }

    private func unwrap(_ data: Data, _ kind: Kind) throws -> Data {
        do {
            return try AES.GCM.open(
                AES.GCM.SealedBox(combined: data), using: device, authenticating: Data([kind.rawValue]))
        } catch {
            throw EnclaveKeyError.unusable("not a key of this Secure Enclave")
        }
    }

    private func available() throws {
        if state.withLock({ $0.unavailable }) { throw EnclaveKeyError.unavailable }
    }
}
