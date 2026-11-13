import CryptoKit
import Foundation
import OSMatesApplication
import OSMatesDomain

// One credential of the machine's key. Its private key is a Secure Enclave key, kept as its dataRepresentation.
struct StoredCredential: Codable, Hashable, Sendable {
    var id: Data
    var site: String
    var siteName: String?
    var userID: Data
    var userName: String?
    var displayName: String?
    var key: Data
    var publicKey: Data
    var discoverable: Bool
    // credProtect, 1 to 3 (CTAP 2.1, 12.1).
    var protection: Int
    // CredRandomWithUV and CredRandomWithoutUV (12.5).
    var hmacWithVerification: Data
    var hmacWithoutVerification: Data
    // When it was made, by the key's own count: newest first in a sign-in (6.2.2 step 11).
    var made: UInt64

    var siteHash: Data { Data(SHA256.hash(data: Data(site.utf8))) }

    // The name the person reads for the account.
    var accountName: String {
        SecurityKey.shown(userName ?? displayName ?? "")
    }
}

// What the sealed file holds.
struct KeyRecords: Codable, Hashable, Sendable {
    var credentials: [StoredCredential] = []
    // CTAP 2.1, 6.5.2.2: built-in user verification attempts left; zero blocks it until a reset.
    var verificationsLeft = SecurityKeyAuthenticator.maximumVerifications
    var made: UInt64 = 0
}

// The records sealed with AES-GCM under a key that a Secure Enclave key agreement key derives: an ephemeral P-256 key
// of each write and the enclave key agree, so only this Mac's Secure Enclave opens the file (ADR-0199).
struct SealedCredentials: Codable, Hashable, Sendable {
    // The enclave key's dataRepresentation and its public key.
    var enclaveKey: Data
    var enclavePublicKey: Data
    var ephemeralPublicKey: Data
    // AES.GCM's combined nonce, ciphertext and tag.
    var box: Data

    static let info = Data("OSMates security key credentials".utf8)
    // The file's largest size, for some hundreds of credentials.
    static let largestFile = 4 << 20

    static func seal(_ records: KeyRecords, enclaveKey: EnclaveKey) throws -> SealedCredentials {
        let enclavePublic = try P256.KeyAgreement.PublicKey(x963Representation: enclaveKey.publicKey)
        let ephemeral = P256.KeyAgreement.PrivateKey()
        let ephemeralPublic = ephemeral.publicKey.x963Representation
        let key = try ephemeral.sharedSecretFromKeyAgreement(with: enclavePublic).hkdfDerivedSymmetricKey(
            using: SHA256.self, salt: ephemeralPublic + enclaveKey.publicKey, sharedInfo: info, outputByteCount: 32)
        let plaintext = try JSONEncoder().encode(records)
        let box = try AES.GCM.seal(plaintext, using: key, authenticating: enclaveKey.publicKey)
        guard let combined = box.combined else { throw CTAPStatus.other }
        return SealedCredentials(
            enclaveKey: enclaveKey.data, enclavePublicKey: enclaveKey.publicKey, ephemeralPublicKey: ephemeralPublic,
            box: combined)
    }

    func open(with enclave: any SecureEnclaveKeys) throws -> KeyRecords {
        let key = try enclave.derivedKey(
            of: enclaveKey, with: ephemeralPublicKey, salt: ephemeralPublicKey + enclavePublicKey, info: Self.info)
        let plaintext = try AES.GCM.open(AES.GCM.SealedBox(combined: box), using: key, authenticating: enclavePublicKey)
        return try JSONDecoder().decode(KeyRecords.self, from: plaintext)
    }

    var enclave: EnclaveKey {
        EnclaveKey(data: enclaveKey, publicKey: enclavePublicKey)
    }

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(self)
    }

    static func decoded(_ data: Data) throws -> SealedCredentials {
        guard data.count <= largestFile else { throw SecurityKeyStoreError.damaged("it is too large") }
        return try JSONDecoder().decode(SealedCredentials.self, from: data)
    }
}

public enum SecurityKeyStoreError: Error, Equatable, Sendable, CustomStringConvertible {
    case damaged(String)

    public var description: String {
        switch self {
        case .damaged(let reason): "The security key's passkeys can't be read: \(reason)."
        }
    }
}
