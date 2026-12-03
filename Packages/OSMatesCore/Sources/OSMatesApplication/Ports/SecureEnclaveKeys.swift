import CryptoKit
import Foundation

// P-256 keys whose private halves never leave the Mac's Secure Enclave. A key is its `dataRepresentation`, which only
// this Mac's Secure Enclave can use, and which the caller keeps; nothing goes into a keychain (ADR-0199).
public protocol SecureEnclaveKeys: Sendable {
    func makeSigningKey() throws -> EnclaveKey
    // An ECDSA signature over SHA-256 of `message`, DER-encoded.
    func signature(for message: Data, with key: Data) throws -> Data
    func makeAgreementKey() throws -> EnclaveKey
    // ECDH of the agreement key with `peer`, an X9.63 public key, through HKDF-SHA-256.
    func derivedKey(of key: Data, with peer: Data, salt: Data, info: Data) throws -> SymmetricKey
}

public struct EnclaveKey: Hashable, Sendable {
    // The key's dataRepresentation.
    public var data: Data
    // X9.63: 0x04, then x and y.
    public var publicKey: Data

    public init(data: Data, publicKey: Data) {
        self.data = data
        self.publicKey = publicKey
    }
}

public enum EnclaveKeyError: Error, Equatable, Sendable, CustomStringConvertible {
    case unavailable
    case unusable(String)

    public var description: String {
        switch self {
        case .unavailable: "This Mac has no Secure Enclave for the security key."
        case .unusable(let reason): "The Secure Enclave refused the security key's key: \(reason)"
        }
    }
}
