import CryptoKit
import Foundation
import Testing

@testable import OSMatesDomain

@Suite struct RemoteWebTests {
    static let site = TailnetName("studio.tail1234.ts.net")!
    static let origin = "https://studio.tail1234.ts.net:7332"

    @Test func aTailnetNameIsAMagicDNSNameUnderTsNet() {
        #expect(TailnetName("Studio.Tail1234.ts.net.")?.rawValue == "studio.tail1234.ts.net")
        #expect(TailnetListener.origin(Self.site) == Self.origin)
        for refused in [
            "ts.net", "tail1234.ts.net", "studio.example.com", "studio..ts.net", "-studio.tail1234.ts.net",
            "stu dio.tail1234.ts.net", "studio.tail1234.ts.net.evil.com", "studio_1.tail1234.ts.net",
        ] {
            #expect(TailnetName(refused) == nil, "\(refused)")
        }
        #expect(Self.site.rpIDHash == Data(SHA256.hash(data: Data("studio.tail1234.ts.net".utf8))))
    }

    @Test func base64URLRoundTripsAndRefusesOtherAlphabets() {
        let bytes = Data((0...255).map { UInt8($0) })
        let text = Base64URL.encode(bytes)
        #expect(!text.contains("+") && !text.contains("/") && !text.contains("="))
        #expect(Base64URL.decode(text) == bytes)
        #expect(Base64URL.decode("ab+c") == nil)
        #expect(Base64URL.decode("a") == nil)
        #expect(Base64URL.decode("QQ") == Data("A".utf8))
    }

    @Test func pushGoesOnlyToTheBrowsersOwnServices() {
        let point = P256.KeyAgreement.PrivateKey().publicKey.x963Representation
        let auth = Data(repeating: 7, count: 16)
        for endpoint in [
            "https://web.push.apple.com/QGuQyavXutnMH", "https://fcm.googleapis.com/fcm/send/abc",
            "https://updates.push.services.mozilla.com/wpush/v2/abc",
            "https://wns2-par02p.notify.windows.com/w/?token=a",
        ] {
            #expect(PushSubscription(endpoint: endpoint, p256dh: point, auth: auth, addedAt: .now) != nil)
        }
        for endpoint in [
            "http://web.push.apple.com/a", "https://web.push.apple.com:8443/a", "https://evil.example/a",
            "https://push.apple.com.evil.example/a", "https://user@web.push.apple.com/a", "https://127.0.0.1/a",
            "https://notweb.push.apple.comx/a",
        ] {
            #expect(
                PushSubscription(endpoint: endpoint, p256dh: point, auth: auth, addedAt: .now) == nil, "\(endpoint)")
        }
        let endpoint = "https://web.push.apple.com/a"
        #expect(PushSubscription(endpoint: endpoint, p256dh: point.dropLast(), auth: auth, addedAt: .now) == nil)
        #expect(PushSubscription(endpoint: endpoint, p256dh: point, auth: auth.dropLast(), addedAt: .now) == nil)
        #expect(
            PushSubscription(endpoint: endpoint, p256dh: Data(repeating: 4, count: 65), auth: auth, addedAt: .now)
                == nil)
    }

    @Test func anInviteCodeIs128BitsAfterTheFragment() {
        let code = PasskeyInvite.makeCode()
        #expect(PasskeyInvite.isCode(code))
        #expect(Base64URL.decode(code)?.count == 16)
        #expect(!PasskeyInvite.isCode(code + "A"))
        #expect(
            PasskeyInvite.link(Self.site, code: code) == "https://studio.tail1234.ts.net:7332/passkeys/new#" + code)
    }

    @Test func aPushMessageCarriesNamesAndTheQuestionNeverGuestText() throws {
        let id = ApprovalID()
        let notice = WebPushNotice(mac: "Studio", machine: "dev", question: id)
        let decoded = try JSONSerialization.jsonObject(with: notice.payload) as? [String: String]
        #expect(decoded == ["mac": "Studio", "machine": "dev", "question": id.rawValue])
    }

    // RFC 8291 section 5 and appendix A, byte for byte.
    @Test func encryptionMatchesRFC8291sExample() throws {
        let senderKey = try #require(Base64URL.decode("yfWPiYE-n46HLnH0KqZOF1fJJU3MYrct3AELtAQ-oRw"))
        let sender = try P256.KeyAgreement.PrivateKey(rawRepresentation: senderKey)
        let receiver = try #require(
            Base64URL.decode(
                "BCVxsr7N_eNgVRqvHtD0zTZsEc6-VV-JvLexhqUzORcxaOzi6-AYWXvTBHm4bjyPjs7Vd8pZGH6SRpkNtoIAiw4"))
        let auth = try #require(Base64URL.decode("BTBZMqHH6r4Tts7J_aSIgg"))
        let salt = try #require(Base64URL.decode("DGv6ra1nlYgDCS1FRnbzlw"))
        let subscription = try #require(
            PushSubscription(
                endpoint: "https://web.push.apple.com/push/JzLQ3raZJfFBR0aqvOMsLrt54w4rJUsV", p256dh: receiver,
                auth: auth, addedAt: .now))
        let body = try WebPush.encrypt(
            Data("When I grow up, I want to be a watermelon".utf8), to: subscription, sender: sender, salt: salt)
        #expect(
            Base64URL.encode(body)
                == "DGv6ra1nlYgDCS1FRnbzlwAAEABBBP4z9KsN6nGRTbVYI_c7VJSPQTBtkgcy27mlmlMoZIIgDll6e3vCYLocInmYWAmS6Tlz"
                + "AC8wEqKK6PBru3jl7A_yl95bQpu6cVPTpK4Mqgkf1CXztLVBSt2Ks3oZwbuwXPXLWyouBWLVWGNWQexSgSxsj_Qulcy4a-fN")
        #expect(body.count == 86 + 42 + 16)
        #expect(throws: WebPush.Problem.tooLarge) {
            try WebPush.encrypt(Data(count: 3994), to: subscription)
        }
    }

    @Test func aVAPIDTokenNamesThePushServiceAndVerifiesWithTheKey() throws {
        let key = P256.Signing.PrivateKey()
        let endpoint = try #require(URL(string: "https://web.push.apple.com/QGuQyavXutnMH?x=1"))
        let expires = Date(timeIntervalSince1970: 1_800_000_000)
        let token = try #require(
            WebPush.token(endpoint: endpoint, subject: Self.origin, expires: expires) {
                try key.signature(for: $0).rawRepresentation
            })
        let parts = token.split(separator: ".").map(String.init)
        #expect(parts.count == 3)
        let header = try JSONSerialization.jsonObject(with: #require(Base64URL.decode(parts[0]))) as? [String: String]
        #expect(header == ["alg": "ES256", "typ": "JWT"])
        let claims = try JSONSerialization.jsonObject(with: #require(Base64URL.decode(parts[1]))) as? [String: Any]
        #expect(claims?["aud"] as? String == "https://web.push.apple.com")
        #expect(claims?["exp"] as? Int == 1_800_000_000)
        #expect(claims?["sub"] as? String == Self.origin)
        let signature = try P256.Signing.ECDSASignature(rawRepresentation: #require(Base64URL.decode(parts[2])))
        #expect(key.publicKey.isValidSignature(signature, for: Data((parts[0] + "." + parts[1]).utf8)))
        let header2 = WebPush.authorization(token: token, key: key.publicKey.x963Representation)
        #expect(header2 == "vapid t=\(token), k=\(Base64URL.encode(key.publicKey.x963Representation))")
        #expect(WebPush.isGone(status: 410) && WebPush.isGone(status: 404) && !WebPush.isGone(status: 429))
    }

    @Test func aWebQuestionSaysWhatTheSheetSaysWithoutTheProgramsPath() {
        let client = AgentClient(
            key: "team:ABC:com.example.agent", kind: .team, name: "Agent\u{7}", executable: "/Applications/Agent.app")
        let question = ApprovalRequest(
            sequence: 3, client: client, session: .remote(RemoteSessionID()),
            subject: .deleteMachine(machine: VirtualMachineID(), name: "dev", snapshots: 0), createdAt: .now)
        let shown = WebQuestion(question)
        #expect(shown.summary == "delete dev")
        #expect(shown.client == "Agent ")
        #expect(shown.machine == "dev")
        #expect(shown.durations.isEmpty)
        let encoded = String(decoding: (try? JSONEncoder().encode(shown)) ?? Data(), as: UTF8.self)
        #expect(!encoded.contains("Applications"))
    }
}

// Assertions and attestations made here with CryptoKit, as a platform authenticator would make them.
@Suite struct WebAuthnTests {
    static let site = RemoteWebTests.site
    static let origin = RemoteWebTests.origin

    static func clientData(_ type: String, challenge: Data, origin: String = origin, extra: String = "") -> Data {
        Data(
            #"{"type":"\#(type)","challenge":"\#(Base64URL.encode(challenge))","origin":"\#(origin)"\#(extra)}"#.utf8)
    }

    static func authenticatorData(
        site: TailnetName = site, flags: UInt8 = 0x05, count: UInt32 = 0, credential: Data? = nil
    ) -> Data {
        var data = site.rpIDHash
        data.append(credential == nil ? flags : flags | 0x40)
        data.append(contentsOf: withUnsafeBytes(of: count.bigEndian) { Array($0) })
        if let credential {
            data.append(Data(repeating: 0, count: 16))
            data.append(contentsOf: [UInt8(credential.count >> 8), UInt8(credential.count & 0xFF)])
            data.append(credential)
            // A COSE key the check doesn't read.
            data.append(contentsOf: [0xA5, 0x01, 0x02])
        }
        return data
    }

    @Test func aRegistrationGivesTheCounterOnceEveryCheckHolds() throws {
        let key = P256.Signing.PrivateKey()
        let challenge = Data(repeating: 9, count: 32)
        let credential = Data(repeating: 3, count: 20)
        let spki = key.publicKey.derRepresentation
        func register(
            _ clientData: Data? = nil, _ authenticatorData: Data? = nil, publicKey: Data? = nil,
            credential sent: Data? = nil
        ) throws(WebAuthn.Problem) -> UInt32 {
            try WebAuthn.checkRegistration(
                clientData: clientData ?? Self.clientData("webauthn.create", challenge: challenge),
                authenticatorData: authenticatorData ?? Self.authenticatorData(count: 2, credential: credential),
                publicKey: publicKey ?? spki, credential: sent ?? credential, challenge: challenge, site: Self.site,
                origin: Self.origin)
        }
        #expect(try register() == 2)
        #expect(throws: WebAuthn.Problem.wrongType) {
            try register(Self.clientData("webauthn.get", challenge: challenge))
        }
        #expect(throws: WebAuthn.Problem.wrongChallenge) {
            try register(Self.clientData("webauthn.create", challenge: Data(repeating: 8, count: 32)))
        }
        #expect(throws: WebAuthn.Problem.wrongOrigin) {
            try register(
                Self.clientData("webauthn.create", challenge: challenge, origin: "https://studio.tail1234.ts.net"))
        }
        #expect(throws: WebAuthn.Problem.crossOrigin) {
            try register(Self.clientData("webauthn.create", challenge: challenge, extra: #","crossOrigin":true"#))
        }
        #expect(throws: WebAuthn.Problem.wrongSite) {
            try register(
                Self.clientData("webauthn.create", challenge: challenge),
                Self.authenticatorData(site: TailnetName("other.tail1234.ts.net")!, credential: credential))
        }
        #expect(throws: WebAuthn.Problem.userNotVerified) {
            try register(
                Self.clientData("webauthn.create", challenge: challenge),
                Self.authenticatorData(flags: 0x01, credential: credential))
        }
        #expect(throws: WebAuthn.Problem.userNotPresent) {
            try register(
                Self.clientData("webauthn.create", challenge: challenge),
                Self.authenticatorData(flags: 0x04, credential: credential))
        }
        #expect(throws: WebAuthn.Problem.wrongCredential) { try register(credential: Data(repeating: 4, count: 20)) }
        #expect(throws: WebAuthn.Problem.wrongCredential) {
            try register(Self.clientData("webauthn.create", challenge: challenge), Self.authenticatorData())
        }
        let rsa = Data([0x30, 0x0D, 0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01])
        #expect(throws: WebAuthn.Problem.notES256) { try register(publicKey: rsa) }
        #expect(throws: WebAuthn.Problem.malformed) {
            try register(Data("not json".utf8))
        }
        #expect(throws: WebAuthn.Problem.malformed) {
            try register(Self.clientData("webauthn.create", challenge: challenge), Data(count: 36))
        }
    }

    @Test func aSignInVerifiesTheSignatureAndARisingCounter() throws {
        let key = P256.Signing.PrivateKey()
        let challenge = Data(repeating: 1, count: 32)
        func signIn(
            count: UInt32, stored: UInt32, signer: P256.Signing.PrivateKey = key, challenge sent: Data = challenge
        ) throws(WebAuthn.Problem) -> UInt32 {
            let clientData = Self.clientData("webauthn.get", challenge: sent)
            let authenticatorData = Self.authenticatorData(count: count)
            let signature =
                (try? signer.signature(for: authenticatorData + Data(SHA256.hash(data: clientData)))
                    .derRepresentation) ?? Data()
            return try WebAuthn.checkAssertion(
                clientData: clientData, authenticatorData: authenticatorData, signature: signature,
                publicKey: key.publicKey.derRepresentation, challenge: challenge, site: Self.site,
                origin: Self.origin, signCount: stored)
        }
        #expect(try signIn(count: 0, stored: 0) == 0)
        #expect(try signIn(count: 6, stored: 5) == 6)
        #expect(throws: WebAuthn.Problem.countWentBack) { try signIn(count: 5, stored: 5) }
        #expect(throws: WebAuthn.Problem.countWentBack) { try signIn(count: 0, stored: 5) }
        #expect(throws: WebAuthn.Problem.badSignature) {
            try signIn(count: 1, stored: 0, signer: P256.Signing.PrivateKey())
        }
        #expect(throws: WebAuthn.Problem.wrongChallenge) {
            try signIn(count: 1, stored: 0, challenge: Data(repeating: 2, count: 32))
        }
    }
}
