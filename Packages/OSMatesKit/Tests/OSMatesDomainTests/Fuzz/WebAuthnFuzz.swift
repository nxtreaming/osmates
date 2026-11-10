import CryptoKit
import Foundation
import OSMatesTesting

@testable import OSMatesDomain

// What the helper reads of a browser's passkey: its client data and authenticator data, a credential, a key and a
// signature, each within its bounds; nothing a key didn't sign is taken (ADR-0103, ADR-0174).
enum WebAuthnFuzz {
    static let site = TailnetName("studio.tail1234.ts.net")
    static let origin = "https://studio.tail1234.ts.net:7332"
    static let challenge = Data(repeating: 7, count: 32)
    static let key = P256.Signing.PrivateKey().publicKey.derRepresentation

    static let target = FuzzTarget(
        name: "webauthn", maximumSize: 8192, words: [0, 1, 32, 37, 55, 1023, 1024, 4096, 4097],
        tokens: [
            Array(#""type":"webauthn.get""#.utf8), Array(#""type":"webauthn.create""#.utf8),
            Array(#""challenge":"BwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwc""#.utf8),
            Array(#""origin":"https://studio.tail1234.ts.net:7332""#.utf8), Array(site?.rpIDHash ?? Data()), [0x45],
            [0x05],
        ],
        seeds: seeds
    ) { bytes in
        guard let site else { fatalError("webauthn: no site to check against") }
        // Three length-prefixed parts: client data, authenticator data, and a signature or a credential.
        var parts: [Data] = []
        var rest = bytes[...]
        for _ in 0..<3 {
            guard rest.count >= 2 else { break }
            let length = Int(rest[rest.startIndex]) << 8 | Int(rest[rest.startIndex + 1])
            rest = rest.dropFirst(2)
            parts.append(Data(rest.prefix(length)))
            rest = rest.dropFirst(length)
        }
        while parts.count < 3 { parts.append(Data()) }
        if let data = try? WebAuthn.AuthenticatorData(parts[1]) {
            guard data.rpIDHash.count == 32,
                data.credential.map({ (1...Passkey.maximumCredential).contains($0.count) }) ?? true
            else { fatalError("webauthn: authenticator data past its bounds") }
        }
        _ = try? WebAuthn.checkRegistration(
            clientData: parts[0], authenticatorData: parts[1], publicKey: key, credential: parts[2],
            challenge: challenge, site: site, origin: origin)
        if (try? WebAuthn.checkAssertion(
            clientData: parts[0], authenticatorData: parts[1], signature: parts[2], publicKey: key,
            challenge: challenge, site: site, origin: origin, signCount: 0)) != nil
        {
            fatalError("webauthn: a sign-in no key signed")
        }
    }

    static func framed(_ parts: [Data]) -> [UInt8] {
        parts.flatMap { [UInt8($0.count >> 8), UInt8($0.count & 0xFF)] + Array($0) }
    }

    static func clientData(_ type: String) -> Data {
        Data(
            #"{"type":"\#(type)","challenge":"\#(Base64URL.encode(challenge))","origin":"\#(origin)"}"#.utf8)
    }

    static func authenticatorData(attested: Bool) -> Data {
        var data = (site?.rpIDHash ?? Data()) + [attested ? 0x45 : 0x05, 0, 0, 0, 1]
        if attested {
            data += Data(count: 16) + [0, 4, 1, 2, 3, 4, 0xA5]
        }
        return data
    }

    static let seeds: [FuzzSeed] = [
        FuzzSeed(
            "create",
            framed([clientData("webauthn.create"), authenticatorData(attested: true), Data([1, 2, 3, 4])])),
        FuzzSeed("get", framed([clientData("webauthn.get"), authenticatorData(attested: false), Data(count: 70)])),
        FuzzSeed("cross-origin", framed([Data(#"{"type":"webauthn.get","crossOrigin":true}"#.utf8), Data(), Data()])),
    ]
}
