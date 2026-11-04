import CryptoKit
import Foundation
import OSMatesDomain
import Testing

// Pairing by a typed code from both keys and committed nonces (ADR-0151 point 4).
struct PairingTests {
    static let hostKey = P256.Signing.PrivateKey()
    static let clientKey = P256.Signing.PrivateKey()
    static let thirdKey = P256.Signing.PrivateKey()

    static func spki(_ key: P256.Signing.PrivateKey) -> Data {
        DeviceFingerprint.p256SPKI(key.publicKey.x963Representation)!
    }

    @Test func matchingCodesWhenNoOneIsInBetween() {
        let clientNonce = PairingNonce.make()
        let hostNonce = PairingNonce.make()
        let (host, client) = (Self.spki(Self.hostKey), Self.spki(Self.clientKey))
        let shownByHost = PairingCode.make(
            hostSPKI: host, clientSPKI: client, clientNonce: clientNonce, hostNonce: hostNonce)
        let shownByClient = PairingCode.make(
            hostSPKI: host, clientSPKI: client, clientNonce: clientNonce, hostNonce: hostNonce)
        #expect(shownByHost == shownByClient)
        #expect(shownByHost.count == 6 && shownByHost.isASCIIDigits())
        // The SPKI is RFC 5480's, which swift-certificates and Security give for a P-256 key.
        #expect(host == Self.hostKey.publicKey.derRepresentation)
        #expect(
            DeviceFingerprint(spki: host) == DeviceFingerprint(p256Point: Self.hostKey.publicKey.x963Representation))
    }

    // A party in between has keys of its own on each side, so each Mac computes from other keys.
    @Test func differentKeysOnEachSideGiveDifferentCodes() {
        var differing = 0
        for _ in 0..<64 {
            let clientNonce = PairingNonce.make()
            let hostNonce = PairingNonce.make()
            let real = PairingCode.make(
                hostSPKI: Self.spki(Self.hostKey), clientSPKI: Self.spki(Self.clientKey), clientNonce: clientNonce,
                hostNonce: hostNonce)
            let between = PairingCode.make(
                hostSPKI: Self.spki(Self.thirdKey), clientSPKI: Self.spki(Self.clientKey), clientNonce: clientNonce,
                hostNonce: hostNonce)
            if real != between { differing += 1 }
        }
        #expect(differing >= 63, "a match is 1 in a million")
        let nonce = PairingNonce.make()
        #expect(
            PairingCode.make(
                hostSPKI: Self.spki(Self.hostKey), clientSPKI: Self.spki(Self.clientKey), clientNonce: nonce,
                hostNonce: nonce)
                != PairingCode.make(
                    hostSPKI: Self.spki(Self.clientKey), clientSPKI: Self.spki(Self.hostKey), clientNonce: nonce,
                    hostNonce: nonce), "the roles are in the code")
    }

    @Test func revealMustMatchTheCommit() throws {
        let nonce = PairingNonce.make()
        let commitment = nonce.commitment
        #expect(commitment.opens(with: nonce))
        #expect(!commitment.opens(with: PairingNonce.make()))
        // On the wire, as 64 hexadecimal digits, and nothing else decodes.
        let encoded = String(decoding: try JSONEncoder().encode(nonce), as: UTF8.self)
        #expect(encoded == "\"\(nonce.bytes.hexText)\"")
        #expect(try JSONDecoder().decode(PairingNonce.self, from: Data(encoded.utf8)) == nonce)
        for refused in ["\"\(String(repeating: "a", count: 62))\"", "\"\(String(repeating: "G", count: 64))\""] {
            #expect(throws: (any Error).self) { try JSONDecoder().decode(PairingNonce.self, from: Data(refused.utf8)) }
        }
    }

    @Test func hostNeedsTheTypedCodeOfTheOtherMac() {
        let start = Date(timeIntervalSince1970: 1000)
        var window = PairingWindow(opened: start)
        let typed1 = window.type("123456", at: start)
        #expect(typed1 == .ended(.nobodyAsked), "no Mac asked yet")
        let fingerprint = DeviceFingerprint(spki: Self.spki(Self.clientKey))
        let ask = PairingAsk(name: "Laptop", fingerprint: fingerprint, code: "042917")
        let asked = window.ask(ask, at: start)
        #expect(asked)
        let other = PairingAsk(name: "Other", fingerprint: DeviceFingerprint(spki: Data([1])), code: "111111")
        let second = window.ask(other, at: start)
        #expect(!second, "one Mac at a time")
        let typed2 = window.type("042918", at: start)
        #expect(typed2 == .wrong(triesLeft: 4))
        let typed3 = window.type("04 29-17", at: start)
        #expect(typed3 == .paired(ask), "spaces and a hyphen between digits are fine")
        #expect(!window.isOpen(at: start), "a pairing closes the window")
        #expect(PairingCode.typed("04291") == nil && PairingCode.typed("o42917") == nil)
    }

    @Test func windowClosesAfter5MinutesOr5Tries() {
        let start = Date(timeIntervalSince1970: 1000)
        var expired = PairingWindow(opened: start)
        #expect(expired.isOpen(at: start.addingTimeInterval(299)))
        #expect(!expired.isOpen(at: start.addingTimeInterval(300)))
        let late = expired.ask(
            PairingAsk(name: "Late", fingerprint: DeviceFingerprint(spki: Data()), code: "000000"),
            at: start.addingTimeInterval(301))
        #expect(!late)
        let typed4 = expired.type("000000", at: start.addingTimeInterval(301))
        #expect(typed4 == .ended(.expired))

        var guessed = PairingWindow(opened: start)
        _ = guessed.ask(
            PairingAsk(name: "Laptop", fingerprint: DeviceFingerprint(spki: Data()), code: "999999"), at: start)
        for left in (1...4).reversed() {
            let typed5 = guessed.type("000000", at: start)
            #expect(typed5 == .wrong(triesLeft: left))
        }
        let typed6 = guessed.type("000000", at: start)
        #expect(typed6 == .ended(.tooManyTries))
        let typed7 = guessed.type("999999", at: start)
        #expect(typed7 == .ended(.tooManyTries), "the right code is too late")
        #expect(!guessed.isOpen(at: start))
    }

    // Pairing frames are whole JSON within their size, with names a Mac shows, never more.
    @Test func pairingMessagesAreStrict() throws {
        let hello = PairingMessage.hello(name: "Laptop", commitment: PairingNonce.make().commitment)
        #expect(try DeviceFrames.pairing(DeviceFrames.encode(hello)) == hello)
        for refused in [
            Data("{}".utf8), Data("[]".utf8), Data([0xFF, 0xFE]),
            DeviceFrames.encode(PairingMessage.paired(as: "")),
            DeviceFrames.encode(PairingMessage.nonce(PairingNonce.make(), host: String(repeating: "x", count: 65))),
            DeviceFrames.encode(PairingMessage.nonce(PairingNonce.make(), host: "line\nbreak")),
            Data(repeating: UInt8(ascii: " "), count: DeviceProtocol.maximumFrame + 1),
        ] {
            #expect(throws: DeviceFrames.Problem.self) { try DeviceFrames.pairing(refused) }
        }
    }
}
