import CryptoKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Security
import SwiftASN1
import Synchronization
import Testing
import X509

@testable import OSMatesRemote

// The browser at the tailnet name (ADR-0174), against fakes of osmatesd, Tailscale and the push services.
@Suite(.timeLimit(.minutes(1))) struct TailnetWebTests {
    static let site = TailnetName("studio.tail1234.ts.net")!
    static let origin = "https://studio.tail1234.ts.net:7332"

    // A certificate for the name as Tailscale's command writes it: the chain, then the key.
    static func pem(
        for name: String = "studio.tail1234.ts.net", key: P256.Signing.PrivateKey = P256.Signing.PrivateKey(),
        signer: P256.Signing.PrivateKey? = nil, notValidAfter: Date = .now.addingTimeInterval(90 * 86400)
    ) throws -> String {
        let issuer = signer ?? key
        let certificate = try Certificate(
            version: .v3, serialNumber: Certificate.SerialNumber(), publicKey: Certificate.PublicKey(key.publicKey),
            notValidBefore: notValidAfter.addingTimeInterval(-91 * 86400), notValidAfter: notValidAfter,
            issuer: try DistinguishedName { CommonName("Test CA") },
            subject: try DistinguishedName { CommonName(name) },
            signatureAlgorithm: .ecdsaWithSHA256,
            extensions: try Certificate.Extensions {
                SubjectAlternativeNames([.dnsName(name)])
                try ExtendedKeyUsage([.serverAuth])
            },
            issuerPrivateKey: Certificate.PrivateKey(issuer))
        return try certificate.serializeAsPEM().pemString + "\n" + key.pemRepresentation + "\n"
    }

    // MARK: - The certificate

    @Test func tailscalesCertificateBecomesAnIdentityInMemoryWhoseKeySigns() throws {
        let identity = try TailnetIdentity(pem: Self.pem(), name: Self.site)
        #expect(identity.chain.count == 1)
        var key: SecKey?
        #expect(SecIdentityCopyPrivateKey(identity.identity, &key) == errSecSuccess)
        let signature = try #require(key).signs()
        #expect(signature)
        #expect(identity.notValidAfter > .now)
    }

    @Test func aCertificateForAnotherNameOrKeyOrExpiredIsRefused() throws {
        #expect(throws: TailnetIdentity.Failure.notForName("studio.tail1234.ts.net")) {
            try TailnetIdentity(pem: Self.pem(for: "laptop.tail1234.ts.net"), name: Self.site)
        }
        let certificateOnly = try Self.pem().components(separatedBy: "-----BEGIN PRIVATE KEY-----")[0]
        #expect(throws: TailnetIdentity.Failure.noKey) { try TailnetIdentity(pem: certificateOnly, name: Self.site) }
        let other = P256.Signing.PrivateKey().pemRepresentation
        #expect(throws: TailnetIdentity.Failure.keyMismatch) {
            try TailnetIdentity(pem: certificateOnly + other, name: Self.site)
        }
        #expect(throws: TailnetIdentity.Failure.expired) {
            try TailnetIdentity(pem: Self.pem(notValidAfter: .now.addingTimeInterval(-60)), name: Self.site)
        }
        #expect(throws: TailnetIdentity.Failure.noCertificate) { try TailnetIdentity(pem: "", name: Self.site) }
    }

    @Test func statusGivesTheNameAddressesAndWhetherTheTailnetIssuesCertificates() throws {
        let json = Data(
            #"""
            {"Version":"1.104.1","BackendState":"Running","Self":{"DNSName":"Studio.tail1234.ts.net.",
            "TailscaleIPs":["100.101.102.103","fd7a:115c:a1e0::1234"]},"CertDomains":["studio.tail1234.ts.net"],
            "Peer":{"x":{"DNSName":"other.tail1234.ts.net."}}}
            """#.utf8)
        let found = try TailscaleCommand.parseStatus(json)
        #expect(found.name == Self.site && found.issuesCertificates)
        #expect(found.addresses == [IPAddress("100.101.102.103")!, IPAddress("fd7a:115c:a1e0::1234")!])
        let noHTTPS = Data(
            #"{"BackendState":"Running","Self":{"DNSName":"studio.tail1234.ts.net.","TailscaleIPs":["100.1.2.3"]}}"#
                .utf8)
        #expect(try TailscaleCommand.parseStatus(noHTTPS).issuesCertificates == false)
        for refused in [
            #"{"BackendState":"Stopped","Self":{"DNSName":"studio.tail1234.ts.net.","TailscaleIPs":["100.1.2.3"]}}"#,
            #"{"BackendState":"Running","Self":{"DNSName":"studio.local.","TailscaleIPs":["100.1.2.3"]}}"#,
            #"{"BackendState":"Running","Self":{"DNSName":"studio.tail1234.ts.net.","TailscaleIPs":[]}}"#, "nonsense",
        ] {
            #expect(throws: TailnetProblem.notConnected) { try TailscaleCommand.parseStatus(Data(refused.utf8)) }
        }
        #expect(TailscaleCommand.candidates.first == "/Applications/Tailscale.app/Contents/MacOS/Tailscale")
    }

    @Test func onlyTailnetPeersToThisMacsTailnetAddressesPassBeforeTLS() {
        let addresses = [IPAddress("100.101.102.103")!]
        let filter = DevicePeerFilter(interfaces: ["bridge100"], ranges: [IPRange("192.168.64.0/24")!])
        func peer(_ remote: String, _ local: String, _ interface: String = "utun4") -> DevicePeer {
            DevicePeer(remote: IPAddress(remote)!, local: IPAddress(local)!, interface: interface)
        }
        #expect(TailnetWebListener.admits(peer("100.64.0.9", "100.101.102.103"), addresses: addresses, filter: filter))
        #expect(
            !TailnetWebListener.admits(peer("192.168.1.9", "100.101.102.103"), addresses: addresses, filter: filter))
        #expect(!TailnetWebListener.admits(peer("100.64.0.9", "192.168.1.2"), addresses: addresses, filter: filter))
        #expect(
            !TailnetWebListener.admits(
                peer("100.64.0.9", "100.101.102.103", "bridge100"), addresses: addresses, filter: filter))
    }

    // MARK: - The endpoint

    struct Browser {
        let endpoint: WebEndpoint
        var cookie: String?

        func head(_ method: String, _ path: String, origin: String? = TailnetWebTests.origin) -> HTTPHead {
            var fields = [HTTPField("Host", "studio.tail1234.ts.net:7332")]
            if let origin { fields.append(HTTPField("Origin", origin)) }
            if method == "POST" { fields.append(HTTPField("Content-Type", "application/json")) }
            if let cookie { fields.append(HTTPField("Cookie", "theme=dark; __Host-osm=\(cookie)")) }
            return HTTPHead(method: method, target: path, fields: fields)
        }

        mutating func send(_ method: String, _ path: String, _ json: [String: Any]? = nil) async throws -> (
            HTTPAnswer, [String: Any]
        ) {
            let head = head(method, path)
            if let refusal = endpoint.screen(head) { return (refusal, [:]) }
            let body = try json.map { try JSONSerialization.data(withJSONObject: $0) } ?? Data()
            guard case .answer(let answer) = await endpoint.respond(to: head, body: body, peer: "100.64.0.9:5000")
            else { throw CancellationError() }
            if let set = answer.fields.first(where: { $0.name == "Set-Cookie" })?.value,
                let value = set.split(separator: ";").first?.split(separator: "=", maxSplits: 1).last
            {
                cookie = String(value)
            }
            let parsed = (try? JSONSerialization.jsonObject(with: answer.body)) as? [String: Any] ?? [:]
            return (answer, parsed)
        }
    }

    func endpoint(_ helper: FakePasskeyHelper, sessions: WebSessions = WebSessions()) -> WebEndpoint {
        WebEndpoint(
            site: Self.site, macName: "Studio", requests: helper, service: helper, sessions: sessions,
            signer: FakePushSigner())
    }

    @Test func theNameTheOriginAndJSONAreCheckedBeforeTheBody() {
        let endpoint = endpoint(FakePasskeyHelper())
        let browser = Browser(endpoint: endpoint)
        #expect(endpoint.screen(browser.head("GET", "/")) == nil)
        var wrongHost = browser.head("GET", "/")
        wrongHost.fields[0] = HTTPField("Host", "studio.tail1234.ts.net")
        #expect(endpoint.screen(wrongHost)?.status == 421)
        wrongHost.fields[0] = HTTPField("Host", "evil.example:7332")
        #expect(endpoint.screen(wrongHost)?.status == 421)
        #expect(endpoint.screen(browser.head("POST", "/v1/web/session/options", origin: nil))?.status == 403)
        #expect(
            endpoint.screen(browser.head("POST", "/v1/web/session/options", origin: "https://evil.example"))?.status
                == 403)
        var form = browser.head("POST", "/v1/web/session/options")
        form.fields.removeAll { $0.name == "Content-Type" }
        form.fields.append(HTTPField("Content-Type", "application/x-www-form-urlencoded"))
        #expect(endpoint.screen(form)?.status == 415)
        #expect(endpoint.screen(browser.head("DELETE", "/v1/web/session"))?.status == 405)
        var large = browser.head("POST", "/v1/web/session")
        large.fields.append(HTTPField("Content-Length", "70000"))
        #expect(endpoint.screen(large)?.status == 413)
    }

    @Test func requestsWithoutASessionAreLimitedTo20ASecondWhateverCookieTheySend() async throws {
        let start = ContinuousClock.now
        let instant = Mutex(start)
        let sessions = WebSessions()
        let authenticator = Authenticator()
        await sessions.follow([authenticator.passkey])
        let endpoint = WebEndpoint(
            site: Self.site, macName: "Studio", requests: FakePasskeyHelper(), service: FakePasskeyHelper(),
            sessions: sessions, signer: nil, clock: { instant.withLock { $0 } })
        var stranger = Browser(endpoint: endpoint)
        stranger.cookie = Base64URL.encode(Data(count: 32))
        for _ in 0..<20 {
            #expect(try await stranger.send("GET", "/v1/web/me").0.status == 200)
        }
        #expect(try await stranger.send("GET", "/v1/web/me").0.status == 429)
        var signedIn = Browser(endpoint: endpoint)
        signedIn.cookie = await sessions.open(authenticator.passkey.id)
        #expect(try await signedIn.send("GET", "/v1/web/me").0.status == 200)
        instant.withLock { $0 = start + .seconds(1) }
        #expect(try await stranger.send("GET", "/v1/web/me").0.status == 200)
    }

    @Test func pagesComeWithAStrictPolicyAndNoCache() async throws {
        var browser = Browser(endpoint: endpoint(FakePasskeyHelper()))
        for path in ["/", "/passkeys/new", "/approve/apr-0123456789ab", "/view/abc", "/app.js", "/sw.js", "/app.css"] {
            let (answer, _) = try await browser.send("GET", path)
            #expect(answer.status == 200, "\(path)")
            let policy = answer.fields.first { $0.name == "Content-Security-Policy" }?.value ?? ""
            #expect(policy.hasPrefix("default-src 'none'; script-src 'self'; style-src 'self'"), "\(path)")
            #expect(policy.contains("frame-ancestors 'none'") && policy.contains("base-uri 'none'"))
            #expect(policy.contains("img-src 'self';") && !policy.contains("data:"), "\(path)")
            #expect(answer.fields.contains(HTTPField("Cache-Control", "no-store")))
            #expect(answer.fields.contains(HTTPField("X-Content-Type-Options", "nosniff")))
        }
        let (unknown, _) = try await browser.send("GET", "/view/../../etc")
        #expect(unknown.status == 401)
        let script = String(decoding: try await browser.send("GET", "/app.js").0.body, as: UTF8.self)
        #expect(!script.contains("innerHTML") && !script.contains("eval(") && !script.contains("http://"))
    }

    // A browser that answers WebAuthn as a platform authenticator does.
    struct Authenticator {
        let key = P256.Signing.PrivateKey()
        let credential = Data((0..<16).map { UInt8($0) })
        var count: UInt32 = 0

        func clientData(_ type: String, _ challenge: String) -> Data {
            Data(#"{"type":"\#(type)","challenge":"\#(challenge)","origin":"\#(TailnetWebTests.origin)"}"#.utf8)
        }

        func authenticatorData(attested: Bool) -> Data {
            var data = TailnetWebTests.site.rpIDHash
            data.append(attested ? 0x45 : 0x05)
            data.append(contentsOf: withUnsafeBytes(of: count.bigEndian) { Array($0) })
            if attested {
                data.append(Data(count: 16))
                data.append(contentsOf: [0, UInt8(credential.count)])
                data.append(credential)
                data.append(contentsOf: [0xA5])
            }
            return data
        }

        func create(_ options: [String: Any], code: String) -> [String: Any] {
            let publicKey = options["publicKey"] as? [String: Any] ?? [:]
            let challenge = publicKey["challenge"] as? String ?? ""
            return [
                "ticket": options["ticket"] as? String ?? "", "code": code, "name": "iPhone",
                "credential": Base64URL.encode(credential),
                "clientData": Base64URL.encode(clientData("webauthn.create", challenge)),
                "authenticatorData": Base64URL.encode(authenticatorData(attested: true)),
                "publicKey": Base64URL.encode(key.publicKey.derRepresentation),
            ]
        }

        func get(_ options: [String: Any]) throws -> [String: Any] {
            let publicKey = options["publicKey"] as? [String: Any] ?? [:]
            let client = clientData("webauthn.get", publicKey["challenge"] as? String ?? "")
            let data = authenticatorData(attested: false)
            let signature = try key.signature(for: data + Data(SHA256.hash(data: client))).derRepresentation
            return [
                "ticket": options["ticket"] as? String ?? "", "credential": Base64URL.encode(credential),
                "clientData": Base64URL.encode(client), "authenticatorData": Base64URL.encode(data),
                "signature": Base64URL.encode(signature),
            ]
        }

        var passkey: TailnetPasskey {
            TailnetPasskey(
                Passkey(
                    id: RemoteDeviceID("key-0123456789ab")!, name: "iPhone", site: TailnetWebTests.site,
                    credential: credential, publicKey: key.publicKey.derRepresentation, signCount: 0, addedAt: .now))
        }
    }

    @Test func aLinksCodeAddsAPasskeyAndSignsTheBrowserIn() async throws {
        let helper = FakePasskeyHelper()
        var browser = Browser(endpoint: endpoint(helper))
        let authenticator = Authenticator()
        let code = PasskeyInvite.makeCode()
        let (optionsAnswer, options) = try await browser.send("POST", "/v1/web/passkeys/options", ["code": code])
        #expect(optionsAnswer.status == 200)
        let publicKey = try #require(options["publicKey"] as? [String: Any])
        #expect((publicKey["rp"] as? [String: String])?["id"] == "studio.tail1234.ts.net")
        #expect(
            (publicKey["authenticatorSelection"] as? [String: String])
                == ["authenticatorAttachment": "platform", "residentKey": "preferred", "userVerification": "required"])
        #expect((publicKey["pubKeyCredParams"] as? [[String: Any]])?.first?["alg"] as? Int == -7)
        #expect(publicKey["attestation"] as? String == "none")

        let (added, _) = try await browser.send("POST", "/v1/web/passkeys", authenticator.create(options, code: code))
        #expect(added.status == 200)
        let cookie = try #require(added.fields.first { $0.name == "Set-Cookie" }?.value)
        #expect(cookie.hasPrefix("__Host-osm="))
        #expect(cookie.hasSuffix("; Secure; HttpOnly; SameSite=Strict; Path=/; Max-Age=43200"))
        #expect(helper.registrations.map(\.code) == [code])
        #expect(helper.registrations.first?.credential == authenticator.credential)
        #expect(try await browser.send("GET", "/v1/web/me").1["signedIn"] as? Bool == true)

        // The same answer again finds its challenge gone.
        var again = Browser(endpoint: browser.endpoint)
        #expect(
            try await again.send("POST", "/v1/web/passkeys", authenticator.create(options, code: code)).0.status == 409)
        // A code that isn't a link's is refused before any challenge.
        #expect(try await again.send("POST", "/v1/web/passkeys/options", ["code": "short"]).0.status == 400)
    }

    @Test func aSignInVerifiesThePasskeyAndOsmatesdTakesItsCounter() async throws {
        let helper = FakePasskeyHelper(
            machines: [RemoteMachine(id: VirtualMachineID(), name: "dev", state: .running, system: .linux)])
        let sessions = WebSessions()
        var authenticator = Authenticator()
        await sessions.follow([authenticator.passkey])
        var browser = Browser(endpoint: endpoint(helper, sessions: sessions))
        #expect(try await browser.send("GET", "/v1/web/machines").0.status == 401)
        #expect(try await browser.send("GET", "/v1/web/me").1["signedIn"] as? Bool == false)

        authenticator.count = 3
        let (_, options) = try await browser.send("POST", "/v1/web/session/options", [:])
        let publicKey = try #require(options["publicKey"] as? [String: Any])
        #expect(publicKey["allowCredentials"] == nil, "no credential id goes to a browser that hasn't signed in")
        #expect(
            publicKey["userVerification"] as? String == "required"
                && publicKey["rpId"] as? String == "studio.tail1234.ts.net")
        let (signedIn, _) = try await browser.send("POST", "/v1/web/session", try authenticator.get(options))
        #expect(signedIn.status == 200)
        #expect(helper.signIns.map(\.1) == [3])
        let (listed, _) = try await browser.send("GET", "/v1/web/machines")
        let machines = try JSONSerialization.jsonObject(with: listed.body) as? [[String: Any]]
        #expect(machines?.first?["name"] as? String == "dev" && machines?.first?["state"] as? String == "running")

        // A signature by another key, or a counter osmatesd refuses, signs nobody in.
        var stranger = Browser(endpoint: browser.endpoint)
        let (_, other) = try await stranger.send("POST", "/v1/web/session/options", [:])
        var forged = try Authenticator().get(other)
        forged["credential"] = Base64URL.encode(authenticator.credential)
        #expect(try await stranger.send("POST", "/v1/web/session", forged).0.status == 403)
        helper.refuse(.deviceNotAllowed("its passkey's counter went back, as a copied passkey's does"))
        let (_, third) = try await stranger.send("POST", "/v1/web/session/options", [:])
        #expect(try await stranger.send("POST", "/v1/web/session", try authenticator.get(third)).0.status == 403)
        #expect(stranger.cookie == nil)

        // A passkey osmatesd no longer lists ends its sessions.
        await sessions.follow([])
        #expect(try await browser.send("GET", "/v1/web/machines").0.status == 401)
    }

    @Test func aSignedInBrowserAnswersThePersonsQuestions() async throws {
        let machine = VirtualMachineID()
        let question = ApprovalRequest(
            sequence: 4, client: AgentClient(key: "team:T:agent", kind: .team, name: "agent"),
            session: .remote(RemoteSessionID()),
            subject: .grant(
                GrantQuestion(
                    target: .machine(machine), machineName: "dev", needed: [.observe, .input], offered: [.guestFiles])),
            createdAt: .now)
        let helper = FakePasskeyHelper(questions: [question])
        let sessions = WebSessions()
        let authenticator = Authenticator()
        await sessions.follow([authenticator.passkey])
        var browser = Browser(endpoint: endpoint(helper, sessions: sessions))
        browser.cookie = await sessions.open(authenticator.passkey.id)

        let (listed, _) = try await browser.send("GET", "/v1/web/questions")
        let shown = try JSONSerialization.jsonObject(with: listed.body) as? [[String: Any]]
        #expect(shown?.first?["id"] as? String == question.id.rawValue)
        #expect(shown?.first?["durations"] as? [String] == ["session", "24h", "always"])

        #expect(
            try await browser.send("POST", "/v1/web/questions/\(question.id)", ["allow": true, "duration": "forever"]).0
                .status == 400)
        let (answered, _) = try await browser.send(
            "POST", "/v1/web/questions/\(question.id)", ["allow": true, "duration": "24h"])
        #expect(answered.status == 200)
        let answer = try #require(helper.answers.first)
        #expect(answer.0 == question.id && answer.2 == authenticator.passkey.id)
        #expect(answer.1 == ApprovalAnswer.allow(duration: .day, scopes: [.observe, .input], shown: 4))
        _ = try await browser.send("POST", "/v1/web/questions/\(question.id)", ["allow": false])
        #expect(helper.answers.last?.1 == ApprovalAnswer.deny)
        #expect(
            try await browser.send("POST", "/v1/web/questions/apr-000000000000", ["allow": true]).0.status == 404)
    }

    @Test func aBrowserSubscribesToItsPushServiceOnly() async throws {
        let helper = FakePasskeyHelper()
        let sessions = WebSessions()
        let authenticator = Authenticator()
        await sessions.follow([authenticator.passkey])
        var browser = Browser(endpoint: endpoint(helper, sessions: sessions))
        browser.cookie = await sessions.open(authenticator.passkey.id)
        let (key, json) = try await browser.send("GET", "/v1/web/push")
        #expect(key.status == 200 && Base64URL.decode(json["key"] as? String ?? "")?.count == 65)
        let point = Base64URL.encode(P256.KeyAgreement.PrivateKey().publicKey.x963Representation)
        let auth = Base64URL.encode(Data(count: 16))
        #expect(
            try await browser.send(
                "POST", "/v1/web/push",
                ["endpoint": "https://evil.example/push", "keys": ["p256dh": point, "auth": auth]]
            ).0.status == 400)
        let (added, _) = try await browser.send(
            "POST", "/v1/web/push",
            ["endpoint": "https://web.push.apple.com/abc", "keys": ["p256dh": point, "auth": auth]])
        #expect(added.status == 200)
        #expect(helper.subscriptions.map(\.1.endpoint) == ["https://web.push.apple.com/abc"])
        _ = try await browser.send("POST", "/v1/web/push/remove", ["endpoint": "https://web.push.apple.com/abc"])
        #expect(helper.removed.map(\.1) == ["https://web.push.apple.com/abc"])
        _ = try await browser.send("POST", "/v1/web/session/end", [:])
        #expect(try await browser.send("GET", "/v1/web/push").0.status == 401)
    }

    // MARK: - Web Push

    // RFC 8291 the other way, as the browser opens it.
    static func open(_ body: Data, with key: P256.KeyAgreement.PrivateKey, auth: Data) throws -> Data {
        let salt = body.prefix(16)
        let idLength = Int(body[body.startIndex + 20])
        let sender = try P256.KeyAgreement.PublicKey(x963Representation: body.dropFirst(21).prefix(idLength))
        let shared = try key.sharedSecretFromKeyAgreement(with: sender)
        let info = Data("WebPush: info".utf8) + [0] + key.publicKey.x963Representation + sender.x963Representation
        let ikm = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: auth, sharedInfo: info, outputByteCount: 32)
        let cek = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: ikm, salt: salt, info: Data("Content-Encoding: aes128gcm".utf8) + [0],
            outputByteCount: 16)
        let nonce = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: ikm, salt: salt, info: Data("Content-Encoding: nonce".utf8) + [0], outputByteCount: 12)
        let record = body.dropFirst(21 + idLength)
        let box = try AES.GCM.SealedBox(
            nonce: AES.GCM.Nonce(data: nonce.withUnsafeBytes { Data($0) }), ciphertext: record.dropLast(16),
            tag: record.suffix(16))
        let padded = try AES.GCM.open(box, using: cek)
        #expect(padded.last == 0x02)
        return padded.dropLast()
    }

    @Test func aNewQuestionGoesToEveryBrowserWithNamesAndItsIdAlone() async throws {
        let browserKey = P256.KeyAgreement.PrivateKey()
        let auth = Data((0..<16).map { UInt8($0) })
        let subscription = try #require(
            PushSubscription(
                endpoint: "https://web.push.apple.com/QGuQ", p256dh: browserKey.publicKey.x963Representation,
                auth: auth, addedAt: .now))
        var passkey = Authenticator().passkey
        passkey.subscriptions = [subscription]
        func question(_ sequence: UInt64, path: String) -> ApprovalRequest {
            ApprovalRequest(
                sequence: sequence, client: AgentClient(key: "k", kind: .team, name: "agent"),
                session: .remote(RemoteSessionID()), subject: .hostFile(path: path, purpose: "installs"),
                createdAt: .now)
        }
        let waiting = question(1, path: "/Users/me/first.iso")
        let helper = FakePasskeyHelper(questions: [waiting])
        let signer = FakePushSigner()
        let transport = FakePushTransport()
        let sender = WebPushSender(
            macName: "Studio", requests: helper, service: helper, signer: signer, transport: transport,
            wait: .milliseconds(50))
        await sender.follow([passkey], serving: Self.site)
        try await Task.sleep(for: .milliseconds(150))
        #expect(transport.posts.isEmpty, "a question shown before is not sent")

        let fresh = question(2, path: "/Users/me/secret-name.iso")
        helper.ask([waiting, fresh])
        let deadline = ContinuousClock.now + .seconds(5)
        while transport.posts.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        await sender.stop()
        let post = try #require(transport.posts.first)
        #expect(transport.posts.count == 1)
        #expect(post.url.absoluteString == "https://web.push.apple.com/QGuQ")
        #expect(post.header("Content-Encoding") == "aes128gcm" && post.header("TTL") == "600")
        let authorization = try #require(post.header("Authorization"))
        let key = Base64URL.encode(try signer.publicKey())
        #expect(authorization.hasPrefix("vapid t=") && authorization.hasSuffix(", k=\(key)"))
        let payload = try Self.open(post.body, with: browserKey, auth: auth)
        let notice = try JSONSerialization.jsonObject(with: payload) as? [String: String]
        #expect(notice == ["mac": "Studio", "question": fresh.id.rawValue])
        #expect(!String(decoding: payload, as: UTF8.self).contains("secret-name"))
    }

    @Test func aSubscriptionThePushServiceSaysIsGoneIsRemoved() async throws {
        let subscription = try #require(
            PushSubscription(
                endpoint: "https://fcm.googleapis.com/fcm/send/x",
                p256dh: P256.KeyAgreement.PrivateKey().publicKey.x963Representation, auth: Data(count: 16),
                addedAt: .now))
        let helper = FakePasskeyHelper()
        let sender = WebPushSender(
            macName: "Studio", requests: helper, service: helper, signer: FakePushSigner(),
            transport: FakePushTransport(status: 410))
        let passkey = Authenticator().passkey
        await sender.send(Data("{}".utf8), to: subscription, of: passkey.id, site: Self.site)
        #expect(helper.removed.map(\.1) == ["https://fcm.googleapis.com/fcm/send/x"])
    }

    // MARK: - The service

    final class FakeListener: TailnetListening, Sendable {
        let closed = Mutex(false)
        let networks = Mutex<[IPRange]>([])

        func update(machineNetworks: [IPRange]) async {
            networks.withLock { $0 = machineNetworks }
        }

        func close() async {
            closed.withLock { $0 = true }
        }
    }

    @Test func theServiceAsksTailscaleOnlyWhileItIsOnAndSaysWhyItDoesntServe() async throws {
        let found = TailnetSelf(name: Self.site, addresses: [IPAddress("100.101.102.103")!], issuesCertificates: false)
        let source = FakeTailnetSource(found: .success(found), pem: .success(try Self.pem()))
        let helper = FakePasskeyHelper()
        let listeners = Mutex<[FakeListener]>([])
        let service = TailnetService(
            source: source, service: helper,
            endpoint: { name in
                WebEndpoint(
                    site: name, macName: "Studio", requests: helper, service: helper, sessions: WebSessions(),
                    signer: nil)
            },
            listen: { _, _, _, _ in
                let listener = FakeListener()
                listeners.withLock { $0.append(listener) }
                return listener
            }, sessions: WebSessions(), push: nil, timing: TailnetService.Timing(retry: .milliseconds(20)))
        await service.follow(RemoteHelperState(sequence: 1, settings: RemoteSettings(local: true)))
        #expect(source.asks == 0)

        await service.follow(RemoteHelperState(sequence: 2, settings: RemoteSettings(tailnet: true)))
        try await eventually { helper.reports.last == .failed(.httpsOff(Self.site)) }
        var serving = found
        serving.issuesCertificates = true
        source.set(found: .success(serving))
        try await eventually { helper.reports.last == .serving(Self.site) }
        #expect(await service.name == Self.site)
        #expect(listeners.withLock { $0.count } == 1)

        await service.follow(
            RemoteHelperState(
                sequence: 3, settings: RemoteSettings(tailnet: true), machineNetworks: [IPRange("10.77.0.0/24")!]))
        #expect(listeners.withLock { $0[0].networks.withLock { $0 } } == [IPRange("10.77.0.0/24")!])

        await service.follow(RemoteHelperState(sequence: 4, settings: RemoteSettings()))
        #expect(listeners.withLock { $0[0].closed.withLock { $0 } })
        #expect(helper.reports.last == .off)
    }

    func eventually(_ condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !(try await condition()), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await condition())
    }

    // MARK: - The listener

    @Test func theListenerServesThePagesOverHTTPWithTheEndpointsChecks() async throws {
        let endpoint = endpoint(FakePasskeyHelper())
        let listener = try await TailnetWebListener(
            port: 0, security: .plain, addresses: [], endpoint: endpoint, machineNetworks: [], admits: { _ in true })
        defer { Task { await listener.close() } }
        let connection = try RawConnection(port: listener.port)
        try connection.send("GET / HTTP/1.1\r\nHost: studio.tail1234.ts.net:7332\r\nConnection: close\r\n\r\n")
        let (answer, closed) = connection.readUntilClosed()
        #expect(answer.hasPrefix("HTTP/1.1 200") && closed)
        #expect(
            answer.contains("content-security-policy: default-src 'none'")
                || answer.contains("Content-Security-Policy: default-src 'none'"))
        let other = try RawConnection(port: listener.port)
        try other.send("GET / HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n")
        #expect(other.readUntilClosed().0.hasPrefix("HTTP/1.1 421"))
    }
}

extension SecKey {
    fileprivate func signs() throws -> Bool {
        var error: Unmanaged<CFError>?
        return SecKeyCreateSignature(self, .ecdsaSignatureMessageX962SHA256, Data("x".utf8) as CFData, &error) != nil
    }
}
