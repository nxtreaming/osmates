import CryptoKit
import Foundation

// The hmac-secret extension at a sign-in (CTAP 2.1, 12.5): the platform's salts, encrypted under the shared secret of
// its key agreement key, and HMAC-SHA-256 under the credential's CredRandom for whether the person was verified.
enum HMACSecret {
    struct Request {
        var platformKey: P256.KeyAgreement.PublicKey
        var salts: Data
        var saltAuth: Data
        var kind: PinUvAuthProtocol
    }

    static func request(_ value: CBOR?) throws(CTAPStatus) -> Request? {
        guard let map = try CTAPRequest.map(value) else { return nil }
        let platformKey = try COSE.agreementKey(map[1])
        guard let salts = try CTAPRequest.bytes(try CTAPRequest.required(map[2])),
            let saltAuth = try CTAPRequest.bytes(try CTAPRequest.required(map[3]))
        else { throw .missingParameter }
        // Absent, it is protocol one, which this key supports.
        let number = try CTAPRequest.unsigned(map[4]) ?? 1
        guard let kind = PinUvAuthProtocol(rawValue: Int(clamping: number)) else { throw .invalidParameter }
        return Request(platformKey: platformKey, salts: salts, saltAuth: saltAuth, kind: kind)
    }

    static func output(
        _ request: Request, for credential: StoredCredential, verified: Bool,
        agreement: [PinUvAuthProtocol: P256.KeyAgreement.PrivateKey]
    ) throws(CTAPStatus) -> Data {
        guard let key = agreement[request.kind],
            let secret = try? request.kind.sharedSecret(key, peer: request.platformKey)
        else { throw .invalidParameter }
        guard request.kind.verify(secret, request.salts, request.saltAuth) else { throw .pinAuthInvalid }
        guard let salts = request.kind.decrypt(secret, request.salts), salts.count == 32 || salts.count == 64 else {
            throw .invalidParameter
        }
        let random = SymmetricKey(
            data: verified ? credential.hmacWithVerification : credential.hmacWithoutVerification)
        var outputs = Data()
        for offset in stride(from: 0, to: salts.count, by: 32) {
            let salt = salts[salts.startIndex + offset..<salts.startIndex + offset + 32]
            outputs.append(contentsOf: HMAC<SHA256>.authenticationCode(for: salt, using: random))
        }
        guard let encrypted = request.kind.encrypt(secret, outputs) else { throw .other }
        return encrypted
    }
}
