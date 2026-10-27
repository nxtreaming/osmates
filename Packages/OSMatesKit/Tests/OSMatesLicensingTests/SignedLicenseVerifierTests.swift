import CryptoKit
import Foundation
import OSMatesDomain
import OSMatesLicensing
import Testing

// The file format the osmates.com issuer signs, pinned by its golden files (ADR-0095 point 3).
@Suite struct SignedLicenseVerifierTests {
    let verifier = SignedLicenseVerifier()

    struct Golden: Decodable {
        var header: [String: String]
        var claims: Claims

        struct Claims: Decodable {
            var iss: String
            var sub: String
            var iat: Int64
            var exp: Int64
            var licensee: String
            var seats: Int
            var periodEnd: Int64

            enum CodingKeys: String, CodingKey {
                case iss, sub, iat, exp, licensee, seats
                case periodEnd = "period_end"
            }
        }
    }

    static func claims(_ changes: [String: Any] = [:]) throws -> Data {
        var claims: [String: Any] = [
            "iss": "https://osmates.com", "sub": "5d1c2b7e-4f3a-4e8b-9c6d-0a1b2c3d4e5f", "iat": 1_793_145_600,
            "exp": 4_073_500_800, "licensee": "Acme Test", "seats": 3, "period_end": 4_070_908_800,
        ]
        claims.merge(changes) { _, new in new }
        return try JSONSerialization.data(withJSONObject: claims)
    }

    static func header(_ members: [String: String]) throws -> String {
        try #require(
            String(data: JSONSerialization.data(withJSONObject: members, options: .sortedKeys), encoding: .utf8))
    }

    @Test func verifiesTheIssuersGoldenFiles() throws {
        let goldens = try JSONDecoder().decode(
            [String: Golden].self, from: Data(TestIssuer.fixture("golden.json").utf8))
        #expect(Set(goldens.keys) == ["golden-paid.osmateslicense", "golden-ended.osmateslicense"])
        for (name, golden) in goldens {
            let token = try TestIssuer.fixture(name)
            let header = try JSONDecoder().decode(
                [String: String].self, from: #require(Base64URL.decode(TestIssuer.parts(of: token)[0])))
            #expect(header == golden.header, "\(name)")
            #expect(golden.claims.iss == License.issuer)
            let expected = License(
                id: try #require(UUID(uuidString: golden.claims.sub)), licensee: golden.claims.licensee,
                seats: golden.claims.seats, issuedAt: Date(timeIntervalSince1970: TimeInterval(golden.claims.iat)),
                periodEnd: Date(timeIntervalSince1970: TimeInterval(golden.claims.periodEnd)),
                expiresAt: Date(timeIntervalSince1970: TimeInterval(golden.claims.exp)))
            #expect(try verifier.verify(token) == expected, "\(name)")
        }
        let paid = try verifier.verify(TestIssuer.fixture("golden-paid.osmateslicense"))
        #expect(paid.licensee == "Acme Test" && paid.seats == 3)
        #expect(paid.standing(at: Date()) == .paid)
        let ended = try verifier.verify(TestIssuer.fixture("golden-ended.osmateslicense"))
        #expect(ended.standing(at: Date()) == .ended)
    }

    @Test func refusesAChangedPayloadOrSignature() throws {
        let golden = try TestIssuer.fixture("golden-paid.osmateslicense")
        let parts = TestIssuer.parts(of: golden)
        let morePeople = Base64URL.encode(try Self.claims(["seats": 30]))
        #expect(throws: LicenseError.badSignature) {
            try verifier.verify([parts[0], morePeople, parts[2]].joined(separator: "."))
        }
        var signature = try #require(Base64URL.decode(parts[2]))
        signature[0] ^= 1
        #expect(throws: LicenseError.badSignature) {
            try verifier.verify([parts[0], parts[1], Base64URL.encode(signature)].joined(separator: "."))
        }
        let ended = TestIssuer.parts(of: try TestIssuer.fixture("golden-ended.osmateslicense"))
        #expect(throws: LicenseError.badSignature) {
            try verifier.verify([parts[0], parts[1], ended[2]].joined(separator: "."))
        }
    }

    @Test func refusesAnUnknownKey() throws {
        let other = try Self.header(["alg": "Ed25519", "kid": "osmates-9", "typ": "osmates-license+jwt"])
        #expect(throws: LicenseError.unknownKey) {
            try verifier.verify(TestIssuer.sign(header: other, claims: Self.claims()))
        }
        // Signed by another key under the test key's name.
        let stranger = Curve25519.Signing.PrivateKey()
        #expect(throws: LicenseError.badSignature) {
            try verifier.verify(TestIssuer.sign(claims: Self.claims(), with: stranger))
        }
        // A Release build trusts the production keys only.
        #expect(throws: LicenseError.unknownKey) {
            try SignedLicenseVerifier(keys: IssuerKeys.production).verify(TestIssuer.sign(claims: Self.claims()))
        }
        #expect(throws: LicenseError.unknownKey) {
            try SignedLicenseVerifier(keys: ["test": "short"]).verify(TestIssuer.sign(claims: Self.claims()))
        }
    }

    @Test func refusesEdDSAAndNone() throws {
        for algorithm in ["EdDSA", "none", "ed25519", "ES256"] {
            let header = try Self.header(["alg": algorithm, "kid": "test", "typ": "osmates-license+jwt"])
            #expect(throws: LicenseError.unsupportedHeader, "\(algorithm)") {
                try verifier.verify(TestIssuer.sign(header: header, claims: Self.claims()))
            }
        }
        let none = try Self.header(["alg": "none", "kid": "test", "typ": "osmates-license+jwt"])
        let unsigned = Base64URL.encode(Data(none.utf8)) + "." + Base64URL.encode(try Self.claims()) + "."
        #expect(throws: LicenseError.unsupportedHeader) { try verifier.verify(unsigned) }
    }

    @Test func refusesAMissingOrOtherType() throws {
        for header in [
            try Self.header(["alg": "Ed25519", "kid": "test"]),
            try Self.header(["alg": "Ed25519", "kid": "test", "typ": "JWT"]),
            try Self.header(["alg": "Ed25519", "kid": "test", "typ": "OSMATES-LICENSE+JWT"]),
            try Self.header(["alg": "Ed25519", "typ": "osmates-license+jwt", "cty": "JWT"]),
        ] {
            #expect(throws: LicenseError.unsupportedHeader, "\(header)") {
                try verifier.verify(TestIssuer.sign(header: header, claims: Self.claims()))
            }
        }
    }

    @Test func refusesExtraHeaderMembers() throws {
        for (name, value) in [
            ("crit", #"["exp"]"#), ("jku", #""https://example.com/keys""#), ("x5u", #""https://example.com/x5""#),
            ("kid2", #""test""#),
        ] {
            let header = #"{"alg":"Ed25519","kid":"test","typ":"osmates-license+jwt",""# + name + #"":"# + value + "}"
            #expect(throws: LicenseError.unsupportedHeader, "\(name)") {
                try verifier.verify(TestIssuer.sign(header: header, claims: Self.claims()))
            }
        }
        let numbered = #"{"alg":"Ed25519","kid":1,"typ":"osmates-license+jwt"}"#
        #expect(throws: LicenseError.unsupportedHeader) {
            try verifier.verify(TestIssuer.sign(header: numbered, claims: Self.claims()))
        }
    }

    @Test func refusesPaddingAndStandardBase64() throws {
        let token = try TestIssuer.sign(claims: Self.claims())
        #expect(try verifier.verify(token).licensee == "Acme Test")
        let parts = TestIssuer.parts(of: token)
        var wrong = [
            [parts[0], parts[1], parts[2] + "=="], [parts[0] + "=", parts[1], parts[2]], [parts[0], parts[1]],
            parts + [parts[2]], [parts[0], parts[1] + " ", parts[2]],
        ]
        let standard = Data(TestIssuer.header.utf8).base64EncodedString()
        if standard.contains(where: { "+/=".contains($0) }) {
            wrong.append([standard, parts[1], parts[2]])
        }
        let signature = try #require(Base64URL.decode(parts[2])).base64EncodedString()
        wrong.append([parts[0], parts[1], signature])
        for parts in wrong {
            #expect(throws: LicenseError.malformed, "\(parts)") { try verifier.verify(parts.joined(separator: ".")) }
        }
        #expect(throws: LicenseError.malformed) {
            try verifier.verify(Base64URL.encode(Data("not json".utf8)) + "." + parts[1] + "." + parts[2])
        }
        #expect(throws: LicenseError.malformed) { try verifier.verify("") }
    }

    @Test func refusesFilesOver16KiB() throws {
        // The token's length grows 4 characters for every 3 bytes of claims.
        func token(padding: Int) throws -> String {
            try TestIssuer.sign(claims: Self.claims(["note": String(repeating: "a", count: padding)]))
        }
        let base = try token(padding: 0).utf8.count
        let fits = (16 * 1024 - base) * 3 / 4 - 3
        let largest = try token(padding: fits)
        #expect(largest.utf8.count <= 16 * 1024)
        #expect(try verifier.verify(largest).seats == 3)
        #expect(throws: LicenseError.tooLarge) { try verifier.verify(token(padding: fits + 12)) }
    }

    @Test func cryptoKitVerifiesRFC8037A4() throws {
        let jws = try TestIssuer.fixture("rfc8037-a4.jws")
        let parts = TestIssuer.parts(of: jws)
        let key = try Curve25519.Signing.PublicKey(rawRepresentation: #require(Base64URL.decode(TestIssuer.x)))
        #expect(try TestIssuer.key().publicKey.rawRepresentation == key.rawRepresentation)
        #expect(String(data: try #require(Base64URL.decode(parts[0])), encoding: .utf8) == #"{"alg":"EdDSA"}"#)
        #expect(
            key.isValidSignature(try #require(Base64URL.decode(parts[2])), for: Data("\(parts[0]).\(parts[1])".utf8)))
        #expect(throws: LicenseError.unsupportedHeader) { try verifier.verify(jws) }
    }
}
