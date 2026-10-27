// Usage: swift scripts/make-license-key.swift <kid>
// Makes an Ed25519 key for the license issuer (ADR-0095 point 4). Its private JWK goes into the login keychain as the
// generic password of service com.osmates.license-signing and account <kid>; the script prints the kid and the public
// key's x for IssuerKeys, then key-check.osmateslicense, a file the key signed that ended when it was made. It writes no
// file, prints no private part and refuses a kid that has an item already.

import CryptoKit
import Foundation
import Security

let service = "com.osmates.license-signing"

func fail(_ message: String, status: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data("make-license-key: \(message)\n".utf8))
    exit(status)
}

func base64URL(_ data: Data) -> String {
    data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
}

let arguments = CommandLine.arguments.dropFirst()
guard arguments.count == 1, let kid = arguments.first else { fail("usage: make-license-key.swift <kid>", status: 64) }
// The kid goes into JSON as it is.
guard kid.wholeMatch(of: #/[a-z0-9][a-z0-9-]{0,31}/#) != nil, kid != "test" else {
    fail("the kid is 1 to 32 lowercase letters, digits and hyphens, and not test", status: 64)
}

let item: [String: Any] = [
    kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: kid,
]
switch SecItemCopyMatching(item as CFDictionary, nil) {
case errSecItemNotFound: break
case errSecSuccess: fail("the login keychain has a key for \(kid) already")
case let status: fail("the keychain could not be searched: \(SecCopyErrorMessageString(status, nil) ?? "" as CFString)")
}

let key = Curve25519.Signing.PrivateKey()
let x = base64URL(key.publicKey.rawRepresentation)
let jwk = #"{"kty":"OKP","crv":"Ed25519","kid":"\#(kid)","d":"\#(base64URL(key.rawRepresentation))","x":"\#(x)"}"#
var added = item
added[kSecAttrLabel as String] = "OSMates license signing key \(kid)"
added[kSecValueData as String] = Data(jwk.utf8)
let status = SecItemAdd(added as CFDictionary, nil)
guard status == errSecSuccess else {
    fail("the key could not be added to the login keychain: \(SecCopyErrorMessageString(status, nil) ?? "" as CFString)")
}

// Ended from the start: exp is iat, and so is the paid period's end.
let now = Int64(Date().timeIntervalSince1970)
let header = #"{"alg":"Ed25519","kid":"\#(kid)","typ":"osmates-license+jwt"}"#
let claims =
    #"{"iss":"https://osmates.com","sub":"\#(UUID().uuidString.lowercased())","iat":\#(now),"exp":\#(now),"#
    + #""licensee":"Key check","seats":1,"period_end":\#(now)}"#
let input = base64URL(Data(header.utf8)) + "." + base64URL(Data(claims.utf8))
guard let signature = try? key.signature(for: Data(input.utf8)) else { fail("the key could not sign") }

print("kid: \(kid)")
print("x: \(x)")
print("key-check.osmateslicense:")
print(input + "." + base64URL(signature))
