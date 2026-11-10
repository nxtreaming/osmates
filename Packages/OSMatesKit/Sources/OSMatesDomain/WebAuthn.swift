import CryptoKit
import Foundation

// WebAuthn Level 3's checks for a relying party with `none` attestation: the browser gives the key as SPKI and the
// authenticator data on its own, so nothing here reads CBOR. ES256 only, user verification required (ADR-0174).
public enum WebAuthn {
    public static let es256 = -7
    public static let challengeSize = 32
    public static let maximumClientData = 4096
    public static let maximumAuthenticatorData = 4096

    public enum Problem: Error, Hashable, Sendable {
        case malformed
        case wrongType
        case wrongChallenge
        case wrongOrigin
        case crossOrigin
        case wrongSite
        case userNotPresent
        case userNotVerified
        case wrongCredential
        case notES256
        case badSignature
        // A counter that didn't rise: the passkey may have been copied.
        case countWentBack
    }

    struct ClientData: Decodable {
        var type: String
        var challenge: String
        var origin: String
        var crossOrigin: Bool?
        var topOrigin: String?
    }

    public struct AuthenticatorData: Hashable, Sendable {
        public static let userPresent: UInt8 = 0x01
        public static let userVerified: UInt8 = 0x04
        public static let attestedCredential: UInt8 = 0x40

        public var rpIDHash: Data
        public var flags: UInt8
        public var signCount: UInt32
        // Only when the flags say attested credential data follows, as at a registration.
        public var credential: Data?

        public init(_ bytes: Data) throws(Problem) {
            let bytes = Data(bytes)
            guard (37...WebAuthn.maximumAuthenticatorData).contains(bytes.count) else { throw .malformed }
            rpIDHash = Data(bytes.prefix(32))
            flags = bytes[32]
            signCount = bytes[33..<37].reduce(0) { $0 << 8 | UInt32($1) }
            guard flags & Self.attestedCredential != 0 else {
                credential = nil
                return
            }
            // The AAGUID, then the credential id's length and the id; the COSE key after it isn't read.
            guard bytes.count >= 55 else { throw .malformed }
            let length = Int(bytes[53]) << 8 | Int(bytes[54])
            guard (1...Passkey.maximumCredential).contains(length), bytes.count >= 55 + length else {
                throw .malformed
            }
            credential = Data(bytes[55..<(55 + length)])
        }
    }

    // A new passkey: `create()` answered our challenge at this name and origin, with the person verified.
    public static func checkRegistration(
        clientData: Data, authenticatorData: Data, publicKey: Data, credential: Data, challenge: Data,
        site: TailnetName, origin: String
    ) throws(Problem) -> UInt32 {
        try check(clientData, type: "webauthn.create", challenge: challenge, origin: origin)
        let data = try AuthenticatorData(authenticatorData)
        try check(data, site: site)
        guard (1...Passkey.maximumCredential).contains(credential.count), data.credential == credential else {
            throw .wrongCredential
        }
        guard isES256Key(publicKey) else { throw .notES256 }
        return data.signCount
    }

    // A sign-in: `get()` signed our challenge with the passkey's key, and its counter rose unless it keeps none.
    public static func checkAssertion(
        clientData: Data, authenticatorData: Data, signature: Data, publicKey: Data, challenge: Data,
        site: TailnetName, origin: String, signCount stored: UInt32
    ) throws(Problem) -> UInt32 {
        try check(clientData, type: "webauthn.get", challenge: challenge, origin: origin)
        let data = try AuthenticatorData(authenticatorData)
        try check(data, site: site)
        guard let key = try? P256.Signing.PublicKey(derRepresentation: publicKey) else { throw .notES256 }
        guard let parsed = try? P256.Signing.ECDSASignature(derRepresentation: signature),
            key.isValidSignature(parsed, for: authenticatorData + Data(SHA256.hash(data: clientData)))
        else { throw .badSignature }
        guard counts(from: stored, to: data.signCount) else { throw .countWentBack }
        return data.signCount
    }

    public static func isES256Key(_ spki: Data) -> Bool {
        (try? P256.Signing.PublicKey(derRepresentation: spki)) != nil
    }

    // Zero on both sides is an authenticator that keeps no counter, as synced passkeys do.
    public static func counts(from stored: UInt32, to new: UInt32) -> Bool {
        (stored == 0 && new == 0) || new > stored
    }

    private static func check(_ clientData: Data, type: String, challenge: Data, origin: String) throws(Problem) {
        guard clientData.count <= maximumClientData,
            let parsed = try? JSONDecoder().decode(ClientData.self, from: clientData)
        else { throw .malformed }
        guard parsed.type == type else { throw .wrongType }
        guard let sent = Base64URL.decode(parsed.challenge), sent.count == challenge.count,
            zip(sent, challenge).reduce(UInt8(0), { $0 | ($1.0 ^ $1.1) }) == 0
        else { throw .wrongChallenge }
        guard parsed.origin == origin else { throw .wrongOrigin }
        guard parsed.crossOrigin != true, parsed.topOrigin == nil else { throw .crossOrigin }
    }

    private static func check(_ data: AuthenticatorData, site: TailnetName) throws(Problem) {
        guard data.rpIDHash == site.rpIDHash else { throw .wrongSite }
        guard data.flags & AuthenticatorData.userPresent != 0 else { throw .userNotPresent }
        guard data.flags & AuthenticatorData.userVerified != 0 else { throw .userNotVerified }
    }
}
