import CryptoKit
import Foundation
import OSMatesDomain
import Testing

// Tokens signed with RFC 8037 A.1's private key, whose public half Debug builds trust as `test`, and the fixtures.
enum TestIssuer {
    static let d = "nWGxne_9WmC6hEr0kuwsxERJxWl7MmkZcDusAxyuf2A"
    static let x = "11qYAYKxCrfVS_7TyWQHOg7hcvPapiMlrwIaaPcHURo"
    static let header = #"{"alg":"Ed25519","kid":"test","typ":"osmates-license+jwt"}"#

    static func key() throws -> Curve25519.Signing.PrivateKey {
        try Curve25519.Signing.PrivateKey(rawRepresentation: #require(Base64URL.decode(d)))
    }

    // CryptoKit's signatures are randomized, so only the issuer's golden files are fixed bytes.
    static func sign(header: String = header, claims: Data, with key: Curve25519.Signing.PrivateKey? = nil) throws
        -> String
    {
        let input = Base64URL.encode(Data(header.utf8)) + "." + Base64URL.encode(claims)
        let signature = try (key ?? self.key()).signature(for: Data(input.utf8))
        return input + "." + Base64URL.encode(signature)
    }

    static func fixture(_ name: String) throws -> String {
        let url = try #require(Bundle.module.url(forResource: "Fixtures/\(name)", withExtension: nil))
        return try String(contentsOf: url, encoding: .utf8).trimmingCharacters(in: .newlines)
    }

    static func parts(of token: String) -> [String] {
        token.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
    }
}
