import CryptoKit
import Foundation
import OSMatesApplication
import OSMatesDomain

// A JWS in compact serialization with exactly the header {"alg":"Ed25519","kid":<key>,"typ":"osmates-license+jwt"}
// (RFC 9864, RFC 8725), signed by a key this build trusts (ADR-0095 point 3).
public struct SignedLicenseVerifier: LicenseVerifier {
    static let algorithm = "Ed25519"
    static let type = "osmates-license+jwt"

    private let keys: [String: String]

    public init(keys: [String: String] = IssuerKeys.trusted) {
        self.keys = keys
    }

    public func verify(_ token: String) throws(LicenseError) -> License {
        guard token.utf8.count <= LicenseFile.maximumSize else { throw .tooLarge }
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, let header = Base64URL.decode(parts[0]), let claims = Base64URL.decode(parts[1]),
            let signature = Base64URL.decode(parts[2])
        else { throw .malformed }
        let kid = try Self.keyID(in: header)
        guard let x = keys[kid].flatMap(Base64URL.decode),
            let key = try? Curve25519.Signing.PublicKey(rawRepresentation: x)
        else { throw .unknownKey }
        guard key.isValidSignature(signature, for: Data("\(parts[0]).\(parts[1])".utf8)) else { throw .badSignature }
        return try License(claims: claims)
    }

    // Any other member, crit, jku and x5u among them, is refused, and so are EdDSA and none.
    static func keyID(in header: Data) throws(LicenseError) -> String {
        guard let members = (try? JSONSerialization.jsonObject(with: header)) as? [String: Any] else {
            throw .malformed
        }
        guard members.count == 3, members["alg"] as? String == algorithm, members["typ"] as? String == type,
            let kid = members["kid"] as? String
        else { throw .unsupportedHeader }
        return kid
    }
}
