import CryptoKit
import Foundation

// Web Push from the Mac itself: RFC 8291's message encryption in RFC 8188's aes128gcm, and RFC 8292's VAPID token. The
// browser maker's push service carries it and can't read it; no server of OSMates' is in between (ADR-0174).
public enum WebPush {
    public static let recordSize: UInt32 = 4096
    // A question waits 10 minutes, so a message older than that tells nothing.
    public static let timeToLive = 600
    // Push services refuse a token valid for more than 24 hours.
    public static let tokenLifetime: TimeInterval = 12 * 60 * 60

    public enum Problem: Error, Hashable, Sendable {
        case badKey
        case tooLarge
    }

    // One record: the payload, its 0x02 delimiter, AES-128-GCM under keys from the ECDH of a fresh sender key and the
    // browser's, mixed with its auth secret.
    public static func encrypt(
        _ plaintext: Data, to subscription: PushSubscription,
        sender: P256.KeyAgreement.PrivateKey = P256.KeyAgreement.PrivateKey(),
        salt: Data = SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
    ) throws(Problem) -> Data {
        guard plaintext.count + 17 <= Int(recordSize) - 86, salt.count == 16 else { throw .tooLarge }
        guard let receiver = try? P256.KeyAgreement.PublicKey(x963Representation: subscription.p256dh),
            let shared = try? sender.sharedSecretFromKeyAgreement(with: receiver)
        else { throw .badKey }
        let senderPoint = sender.publicKey.x963Representation
        let keyInfo = Data("WebPush: info".utf8) + [0] + subscription.p256dh + senderPoint
        let ikm = shared.hkdfDerivedSymmetricKey(
            using: SHA256.self, salt: subscription.auth, sharedInfo: keyInfo, outputByteCount: 32)
        let cek = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: ikm, salt: salt, info: Data("Content-Encoding: aes128gcm".utf8) + [0],
            outputByteCount: 16)
        let nonce = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: ikm, salt: salt, info: Data("Content-Encoding: nonce".utf8) + [0], outputByteCount: 12)
        let sealed: AES.GCM.SealedBox
        do {
            sealed = try AES.GCM.seal(
                plaintext + [0x02], using: cek, nonce: try AES.GCM.Nonce(data: nonce.withUnsafeBytes { Data($0) }))
        } catch {
            throw .badKey
        }
        var header = salt
        header.append(contentsOf: withUnsafeBytes(of: recordSize.bigEndian) { Array($0) })
        header.append(UInt8(senderPoint.count))
        header.append(senderPoint)
        return header + sealed.ciphertext + sealed.tag
    }

    // `aud` is the endpoint's origin, `sub` the page's own: push services want a way to reach the sender.
    public static func token(
        endpoint: URL, subject: String, expires: Date, sign: (Data) throws -> Data
    ) rethrows -> String? {
        guard let scheme = endpoint.scheme, let host = endpoint.host() else { return nil }
        let claims = Claims(aud: "\(scheme)://\(host)", exp: Int(expires.timeIntervalSince1970), sub: subject)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let body = try? encoder.encode(claims) else { return nil }
        let input =
            Base64URL.encode(Data(#"{"alg":"ES256","typ":"JWT"}"#.utf8)) + "." + Base64URL.encode(body)
        let signature = try sign(Data(input.utf8))
        guard signature.count == 64 else { return nil }
        return input + "." + Base64URL.encode(signature)
    }

    // RFC 8292 section 3: the token and the application server's key, its uncompressed point.
    public static func authorization(token: String, key: Data) -> String {
        "vapid t=\(token), k=\(Base64URL.encode(key))"
    }

    struct Claims: Encodable {
        var aud: String
        var exp: Int
        var sub: String
    }

    // 404 and 410 say the subscription is gone; the others leave it for the next question.
    public static func isGone(status: Int) -> Bool {
        status == 404 || status == 410
    }
}
