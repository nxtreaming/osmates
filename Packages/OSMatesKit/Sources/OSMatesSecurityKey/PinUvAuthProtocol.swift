import CommonCrypto
import CryptoKit
import Foundation

// PIN/UV auth protocols one and two (CTAP 2.1, 6.5.6 and 6.5.7): a P-256 key agreement key made afresh at power-up,
// a shared secret with the platform's key, AES-256-CBC without padding and HMAC-SHA-256.
enum PinUvAuthProtocol: Int, CaseIterable, Sendable {
    case one = 1
    case two = 2

    // Two first, the one 6.5 makes mandatory (CTAP 2.1, 9).
    static let preferred: [PinUvAuthProtocol] = [.two, .one]

    // ecdh(peerCoseKey): Z, the shared point's x, through kdf.
    func sharedSecret(_ key: P256.KeyAgreement.PrivateKey, peer: P256.KeyAgreement.PublicKey) throws -> Data {
        let z = try key.sharedSecretFromKeyAgreement(with: peer).withUnsafeBytes { Data($0) }
        switch self {
        case .one:
            return Data(SHA256.hash(data: z))
        case .two:
            // Two calls of HKDF, not one of 64 bytes (6.5.7).
            func derive(_ info: String) -> Data {
                HKDF<SHA256>.deriveKey(
                    inputKeyMaterial: SymmetricKey(data: z), salt: Data(count: 32), info: Data(info.utf8),
                    outputByteCount: 32
                ).withUnsafeBytes { Data($0) }
            }
            return derive("CTAP2 HMAC key") + derive("CTAP2 AES key")
        }
    }

    func encrypt(_ secret: Data, _ plaintext: Data) -> Data? {
        switch self {
        case .one:
            return AESCBC.run(CCOperation(kCCEncrypt), key: secret.prefix(32), iv: Data(count: 16), plaintext)
        case .two:
            let iv = randomBytes(16)
            return AESCBC.run(CCOperation(kCCEncrypt), key: secret.suffix(32), iv: iv, plaintext).map { iv + $0 }
        }
    }

    func decrypt(_ secret: Data, _ ciphertext: Data) -> Data? {
        switch self {
        case .one:
            return AESCBC.run(CCOperation(kCCDecrypt), key: secret.prefix(32), iv: Data(count: 16), ciphertext)
        case .two:
            guard ciphertext.count >= 16 else { return nil }
            return AESCBC.run(
                CCOperation(kCCDecrypt), key: secret.suffix(32), iv: Data(ciphertext.prefix(16)),
                Data(ciphertext.dropFirst(16)))
        }
    }

    // Protocol one keeps the first 16 bytes of the MAC; two uses the first 32 bytes of a longer key.
    func authenticate(_ key: Data, _ message: Data) -> Data {
        let mac = Data(HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: key.prefix(32))))
        return self == .one ? Data(mac.prefix(16)) : mac
    }

    func verify(_ key: Data, _ message: Data, _ signature: Data) -> Bool {
        let expected = authenticate(key, message)
        guard signature.count == expected.count else { return false }
        return zip(signature, expected).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    // getPublicKey: a COSE_Key with alg -25, ECDH-ES+HKDF-256, though that is not the algorithm used (6.5.6).
    static func coseKey(_ key: P256.KeyAgreement.PublicKey) -> CBOR {
        COSE.ec2(key.x963Representation, algorithm: COSE.ecdhES256)
    }
}

// AES-256-CBC through CommonCrypto, which CryptoKit lacks; whole blocks only, without padding.
enum AESCBC {
    static func run(_ operation: CCOperation, key: Data, iv: Data, _ input: Data) -> Data? {
        guard key.count == kCCKeySizeAES256, iv.count == kCCBlockSizeAES128, input.count % kCCBlockSizeAES128 == 0
        else { return nil }
        guard !input.isEmpty else { return Data() }
        var output = Data(count: input.count)
        var moved = 0
        let status = output.withUnsafeMutableBytes { out in
            input.withUnsafeBytes { inBytes in
                key.withUnsafeBytes { keyBytes in
                    iv.withUnsafeBytes { ivBytes in
                        CCCrypt(
                            operation, CCAlgorithm(kCCAlgorithmAES), 0, keyBytes.baseAddress, key.count,
                            ivBytes.baseAddress, inBytes.baseAddress, input.count, out.baseAddress, out.count, &moved)
                    }
                }
            }
        }
        guard status == CCCryptorStatus(kCCSuccess), moved == input.count else { return nil }
        return output
    }
}

// COSE_Key (RFC 9052, 7) of a P-256 point, as CTAP sends keys.
enum COSE {
    static let es256 = -7
    static let ecdhES256 = -25

    static func ec2(_ x963: Data, algorithm: Int) -> CBOR {
        let point = [UInt8](x963)
        return CBOR.map([
            (1, 2), (3, CBOR(algorithm)), (-1, 1), (-2, .bytes(Data(point[1..<33]))),
            (-3, .bytes(Data(point[33..<65]))),
        ])
    }

    // The platform's key agreement key: EC2 on P-256 with its alg, and a point on the curve (6.5.6 ecdh).
    static func agreementKey(_ value: CBOR?) throws(CTAPStatus) -> P256.KeyAgreement.PublicKey {
        guard let value else { throw .missingParameter }
        guard let map = value.map else { throw .cborUnexpectedType }
        guard map[1]?.integer == 2, map[-1]?.integer == 1, map[3]?.integer != nil, let x = map[-2]?.bytes,
            let y = map[-3]?.bytes, x.count == 32, y.count == 32,
            let key = try? P256.KeyAgreement.PublicKey(x963Representation: Data([4]) + x + y)
        else { throw .invalidParameter }
        return key
    }
}

// SystemRandomNumberGenerator is arc4random_buf, the system's cryptographic generator.
func randomBytes(_ count: Int) -> Data {
    var generator = SystemRandomNumberGenerator()
    return Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
}
