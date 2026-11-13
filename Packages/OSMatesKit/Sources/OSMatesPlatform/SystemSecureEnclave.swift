import CryptoKit
import Foundation
import OSMatesApplication

// CryptoKit's Secure Enclave keys, made without an access group or a keychain item: a key lives as its
// dataRepresentation, which only this Mac's Secure Enclave can use (ADR-0199).
public struct SystemSecureEnclave: SecureEnclaveKeys {
    public init() {}

    public func makeSigningKey() throws -> EnclaveKey {
        try available()
        let key = try enclave { try SecureEnclave.P256.Signing.PrivateKey() }
        return EnclaveKey(data: key.dataRepresentation, publicKey: key.publicKey.x963Representation)
    }

    public func signature(for message: Data, with key: Data) throws -> Data {
        try available()
        let privateKey = try enclave { try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: key) }
        return try enclave { try privateKey.signature(for: message).derRepresentation }
    }

    public func makeAgreementKey() throws -> EnclaveKey {
        try available()
        let key = try enclave { try SecureEnclave.P256.KeyAgreement.PrivateKey() }
        return EnclaveKey(data: key.dataRepresentation, publicKey: key.publicKey.x963Representation)
    }

    public func derivedKey(of key: Data, with peer: Data, salt: Data, info: Data) throws -> SymmetricKey {
        try available()
        let privateKey = try enclave { try SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: key) }
        let secret = try enclave {
            try privateKey.sharedSecretFromKeyAgreement(with: P256.KeyAgreement.PublicKey(x963Representation: peer))
        }
        return secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: salt, sharedInfo: info, outputByteCount: 32)
    }

    private func available() throws {
        guard SecureEnclave.isAvailable else { throw EnclaveKeyError.unavailable }
    }

    private func enclave<T>(_ work: () throws -> T) throws -> T {
        do {
            return try work()
        } catch {
            throw EnclaveKeyError.unusable(String(describing: error))
        }
    }
}
