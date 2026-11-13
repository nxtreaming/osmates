import CryptoKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesSecurityKey

// Each CTAP 2.1 command (6) and its errors, with the person's answers scripted and a fake Secure Enclave.
@Suite(.timeLimit(.minutes(1))) struct SecurityKeyAuthenticatorTests {
    typealias Harness = SecurityKeyHarness
    static let ok: UInt8 = 0x00

    // MARK: - authenticatorGetInfo (6.4)

    @Test func tellsWhatItIs() async throws {
        let key = try Harness()
        let info = try #require(try await key.send(0x04).body)
        #expect(info[1] == .array(["FIDO_2_0", "FIDO_2_1"]))
        #expect(info[2] == .array(["credProtect", "hmac-secret"]))
        #expect(info[3]?.bytes?.count == 16)
        let options = try #require(info[4]?.map)
        for option in ["rk", "up", "uv", "credMgmt", "pinUvAuthToken", "makeCredUvNotRqd"] {
            #expect(options[option] == true, "\(option)")
        }
        #expect(options["plat"] == false)
        // No PIN, so neither clientPin nor what goes with it (6.4).
        #expect(options["clientPin"] == nil && options["alwaysUv"] == nil)
        #expect(info[5] == 7609)
        #expect(info[6] == .array([2, 1]))
        #expect(info[9] == .array(["usb"]))
        #expect(info[0x0A] == .array([CBOR.map([("alg", -7), ("type", "public-key")])]))
        #expect(info[0x14] == CBOR(SecurityKeyAuthenticator.credentialLimit))
        #expect(key.consent.asked.isEmpty)
    }

    // MARK: - authenticatorMakeCredential (6.1)

    @Test func makesADiscoverableCredentialTheSiteCanVerify() async throws {
        let key = try Harness([.confirmed(account: nil), .confirmed(account: nil)])
        let response = try await key.send(0x01, Harness.makeCredential())
        #expect(response.ok)
        let body = try #require(response.body)
        // Attestation `none`: no statement (WebAuthn 8.7).
        #expect(body[1] == "none")
        #expect(body[3] == CBOR.map([:]))
        let made = try Harness.made(response)
        let data = made.authenticatorData
        #expect(data.prefix(32) == Data(SHA256.hash(data: Data(Harness.site.utf8))))
        #expect(data[32] == 0x01 | 0x04 | 0x40)
        #expect(data[33..<37] == Data([0, 0, 0, 0]))
        #expect(data[37..<53] == SecurityKeyAuthenticator.aaguidBytes)
        #expect(made.id.count == 32)
        #expect(
            key.consent.asked == [
                SecurityKeyQuestion(machine: Harness.machine, purpose: .register(site: Harness.site, account: "alice"))
            ])
        // The start's empty file and its agreement key, then the passkey.
        #expect(key.storage.writes == 2)
        #expect(key.enclave.made == 2)

        let assertion = try await key.send(0x02, Harness.getAssertion(uv: true))
        #expect(assertion.ok)
        #expect(try Harness.verifies(assertion, with: made.publicKey))
        let user = try #require(assertion.body?[4]?.map)
        #expect(user["id"] == .bytes(Data("alice-id".utf8)))
        #expect(user["name"] == "alice")
        #expect(assertion.body?[1]?.map?["id"] == .bytes(made.id))
        #expect(key.consent.asked.last?.purpose == .signIn(site: Harness.site, accounts: ["alice"]))
    }

    // makeCredUvNotRqd: a non-discoverable credential with the person's presence alone; a discoverable one needs user
    // verification (6.1.2 step 7).
    @Test func makesANonDiscoverableCredentialWithPresenceAlone() async throws {
        let key = try Harness([.confirmed(account: nil)])
        let response = try await key.send(0x01, Harness.makeCredential(rk: false, uv: nil))
        #expect(response.ok)
        #expect(try Harness.made(response).authenticatorData[32] == 0x01 | 0x40)
        #expect(try await key.send(0x01, Harness.makeCredential(rk: true, uv: nil)).status == 0x27)
        #expect(key.consent.asked.count == 1)
    }

    @Test func refusesWhatThePersonRefuses() async throws {
        let key = try Harness([.declined, .notVerified, .declined])
        #expect(try await key.send(0x01, Harness.makeCredential()).status == 0x27)
        // A failed Touch ID or password counts against the retries (6.5.3.1); a refusal does not.
        #expect(try await key.send(0x01, Harness.makeCredential()).status == 0x27)
        let retries = try await key.send(0x06, CBOR.map([(2, 7)]))
        #expect(retries.body?[5] == CBOR(SecurityKeyAuthenticator.maximumVerifications - 1))
        #expect(try await key.send(0x01, Harness.makeCredential(rk: false, uv: nil)).status == 0x27)
        // The retries' count, sealed with the start's key, which seals the file.
        #expect(key.storage.writes == 2)
        #expect(key.enclave.made == 1)
    }

    // The key never answers for the person: without an answer in 30 seconds, it times out (6.5.3.1, 6.1.2 step 14).
    @Test func timesOutWithoutThePerson() async throws {
        let key = try Harness()
        async let verified = key.send(0x01, Harness.makeCredential())
        try await key.timesOut()
        #expect(try await verified.status == 0x2F)
        async let present = key.send(0x01, Harness.makeCredential(rk: false, uv: nil))
        try await key.timesOut()
        #expect(try await present.status == 0x27)
        #expect(key.enclave.made == 1, "the start's agreement key alone")
    }

    @Test func blocksVerificationAfterItsRetries() async throws {
        let failures = [SecurityKeyAnswer](
            repeating: .notVerified, count: SecurityKeyAuthenticator.maximumVerifications)
        let key = try Harness(failures)
        for _ in failures.dropLast() {
            #expect(try await key.send(0x01, Harness.makeCredential()).status == 0x27)
        }
        #expect(try await key.send(0x01, Harness.makeCredential()).status == 0x32)
        #expect(try await key.send(0x01, Harness.makeCredential()).status == 0x32)
        #expect(key.consent.asked.count == failures.count)
    }

    @Test func tellsTheSiteItHasACredentialAfterThePersonAnswers() async throws {
        let key = try Harness([.confirmed(account: nil), .declined])
        let made = try Harness.made(try await key.send(0x01, Harness.makeCredential(rk: false, uv: nil)))
        let response = try await key.send(
            0x01, Harness.makeCredential(user: "bob", rk: false, uv: nil, excluded: [Data(count: 32), made.id]))
        #expect(response.status == 0x19)
        #expect(key.consent.asked.last?.purpose == .alreadyRegistered(site: Harness.site))
        // Another site's credential is not this one's.
        let other = try Harness([.confirmed(account: nil)])
        #expect(try await other.send(0x01, Harness.makeCredential(site: "example.com", excluded: [made.id])).ok)
    }

    static let refusedRequests: [(String, UInt8)] = [
        // CTAP2_ERR_INVALID_OPTION: up is false (6.1.2 step 5).
        ("up", 0x2C),
        ("algorithm", 0x26),
        ("missing", 0x14),
        ("type", 0x11),
        ("cbor", 0x12),
        ("enterprise", 0x02),
        ("protocolMissing", 0x14),
        ("protocolUnknown", 0x02),
        ("hash", 0x03),
        ("userID", 0x03),
        ("credProtect", 0x02),
        ("command", 0x01),
        ("empty", 0x03),
        ("notMap", 0x11),
    ]

    @Test(arguments: refusedRequests.map(\.0)) func refusesMalformedRequests(_ name: String) async throws {
        let key = try Harness([.confirmed(account: nil)])
        let expected = try #require(Self.refusedRequests.first { $0.0 == name }?.1)
        var request = CBOREncoder.encode(Harness.makeCredential())
        func replacing(_ member: Int, with value: CBOR?) -> Data {
            var entries = Harness.makeCredential().map!.entries.map { ($0.key, $0.value) }
            entries.removeAll { $0.0 == CBOR(member) }
            if let value { entries.append((CBOR(member), value)) }
            return CBOREncoder.encode(CBOR.map(CBORMap(entries)))
        }
        switch name {
        case "up": request = CBOREncoder.encode(Harness.makeCredential(up: false))
        case "algorithm": request = CBOREncoder.encode(Harness.makeCredential(algorithms: [-257, -8]))
        case "missing": request = replacing(1, with: nil)
        case "type": request = replacing(2, with: "webauthn.io")
        case "cbor": request = request.dropLast()
        case "enterprise": request = replacing(0x0A, with: 1)
        case "protocolMissing": request = replacing(8, with: .bytes(Data(count: 32)))
        case "protocolUnknown":
            request = CBOREncoder.encode(Harness.makeCredential(pinUvAuth: (Data(count: 32), 3)))
        case "hash": request = replacing(1, with: .bytes(Data(count: 20)))
        case "userID":
            request = CBOREncoder.encode(Harness.makeCredential(userID: Data(count: 65)))
        case "credProtect":
            request = CBOREncoder.encode(Harness.makeCredential(extensions: CBOR.map([("credProtect", 4)])))
        case "command":
            #expect(try await key.raw(Data([0x09])).status == expected)
            return
        case "empty":
            #expect(try await key.raw(Data()).status == expected)
            return
        case "notMap": request = CBOREncoder.encode(.array([1]))
        default: Issue.record("no request named \(name)")
        }
        #expect(try await key.raw(Data([0x01]) + request).status == expected)
        #expect(key.enclave.made == 1, "the start's agreement key alone")
    }

    // A platform that sends a pinUvAuthParam of no bytes asks which key the person means; this one has no PIN
    // (6.1.2 step 1, 6.2.2 step 1).
    @Test func answersAnEmptyPinUvAuthParamWithoutAPin() async throws {
        let key = try Harness([.confirmed(account: nil), .declined])
        let probe = Harness.makeCredential(pinUvAuth: (Data(), 2))
        #expect(try await key.send(0x01, probe).status == 0x35)
        #expect(try await key.send(0x02, Harness.getAssertion(pinUvAuth: (Data(), 2))).status == 0x27)
        #expect(key.consent.asked.map(\.purpose) == [.select, .select])
    }

    // MARK: - The pinUvAuthToken (6.5)

    @Test(arguments: [PinUvAuthProtocol.two, .one]) func makesAndUsesATokenByTouchID(_ kind: PinUvAuthProtocol)
        async throws
    {
        let key = try Harness([.confirmed(account: nil), .confirmed(account: nil)])
        let platform = Platform(kind: kind)
        let (status, token) = try await platform.token(from: key, permissions: 0x01 | 0x02)
        #expect(status == Self.ok)
        let current = try #require(token)
        #expect(current.count == 32)
        #expect(key.consent.asked.last?.purpose == .register(site: Harness.site, account: nil))
        let parameter = kind.authenticate(current, Harness.clientDataHash)
        let response = try await key.send(0x01, Harness.makeCredential(uv: nil, pinUvAuth: (parameter, kind.rawValue)))
        #expect(response.ok)
        // The sheet for the token was the person's presence and verification: no second one.
        #expect(key.consent.asked.count == 1)
        #expect(try Harness.made(response).authenticatorData[32] == 0x01 | 0x04 | 0x40)
        // Its presence tested, the token keeps no permission (6.5.5.7).
        let again = try await key.send(0x01, Harness.makeCredential(uv: nil, pinUvAuth: (parameter, kind.rawValue)))
        #expect(again.status == 0x33)
    }

    @Test func refusesTokensItCannotGive() async throws {
        let key = try Harness([.declined, .timedOut, .notVerified])
        let platform = Platform(kind: .two)
        // mc and ga need their RP ID, so the sheet names the site (6.5.5.7).
        #expect(try await platform.token(from: key, permissions: 0x01, site: nil).status == 0x14)
        #expect(try await platform.token(from: key, permissions: 0).status == 0x02)
        #expect(try await platform.token(from: key, permissions: 0x10).status == 0x40)
        #expect(try await platform.token(from: key, permissions: 0x08).status == 0x40)
        // cm goes alone: a sheet for a site's sign-in or new passkey doesn't say that it manages them too.
        #expect(try await platform.token(from: key, permissions: 0x04 | 0x01).status == 0x40)
        #expect(try await platform.token(from: key, permissions: 0x04 | 0x02).status == 0x40)
        #expect(key.consent.asked.isEmpty)
        #expect(try await platform.token(from: key, permissions: 0x02).status == 0x27)
        #expect(try await platform.token(from: key, permissions: 0x02).status == 0x2F)
        #expect(try await platform.token(from: key, permissions: 0x02).status == 0x3F)
        // PIN subcommands: the key has no PIN.
        for subcommand in [1, 3, 4, 5, 9] {
            #expect(try await key.send(0x06, CBOR.map([(1, 2), (2, CBOR(subcommand))])).status == 0x3E)
        }
        #expect(try await key.send(0x06, CBOR.map([(1, 7), (2, 2)])).status == 0x02)
        #expect(try await key.send(0x06, CBOR.map([(2, 2)])).status == 0x14)
    }

    @Test func tokenGoesWhenItIsNotUsed() async throws {
        let key = try Harness([.confirmed(account: nil)])
        let platform = Platform(kind: .two)
        let token = try #require(try await platform.token(from: key, permissions: 0x02).token)
        key.clock.advance(by: SecurityKeyAuthenticator.firstUseLimit)
        let parameter = PinUvAuthProtocol.two.authenticate(token, Harness.clientDataHash)
        #expect(try await key.send(0x02, Harness.getAssertion(pinUvAuth: (parameter, 2))).status == 0x33)
    }

    @Test func refusesATokenForAnotherSite() async throws {
        let key = try Harness([.confirmed(account: nil)])
        let platform = Platform(kind: .two)
        let token = try #require(try await platform.token(from: key, permissions: 0x01).token)
        let parameter = PinUvAuthProtocol.two.authenticate(token, Harness.clientDataHash)
        let other = Harness.makeCredential(site: "example.com", uv: nil, pinUvAuth: (parameter, 2))
        #expect(try await key.send(0x01, other).status == 0x33)
        let forged = Harness.makeCredential(uv: nil, pinUvAuth: (Data(count: 32), 2))
        #expect(try await key.send(0x01, forged).status == 0x33)
    }

    // MARK: - authenticatorGetAssertion (6.2) and authenticatorGetNextAssertion (6.3)

    // up false: a platform's silent check of an allow list, which no sheet asks and whose UP flag is clear.
    @Test func signsSilentlyWithoutClaimingPresence() async throws {
        let key = try Harness([.confirmed(account: nil)])
        let made = try Harness.made(try await key.send(0x01, Harness.makeCredential(rk: false, uv: nil)))
        let response = try await key.send(0x02, Harness.getAssertion(allowed: [made.id], up: false))
        #expect(response.ok)
        #expect(response.body?[2]?.bytes?[32] == 0)
        #expect(try Harness.verifies(response, with: made.publicKey))
        #expect(response.body?[4] == nil)
        #expect(key.consent.asked.count == 1)
        #expect(try await key.send(0x02, Harness.getAssertion(allowed: [Data(count: 32)], up: false)).status == 0x2E)
        #expect(try await key.send(0x02, Harness.getAssertion(site: "example.com", up: false)).status == 0x2E)
    }

    // The Mac's sheet is the key's display: the person picks among the site's accounts, newest first (6.2.2 step 11).
    @Test func letsThePersonPickAnAccount() async throws {
        let key = try Harness([.confirmed(account: nil), .confirmed(account: nil), .confirmed(account: 1)])
        let alice = try Harness.made(try await key.send(0x01, Harness.makeCredential()))
        _ = try Harness.made(
            try await key.send(0x01, Harness.makeCredential(user: "bob", userID: Data("bob-id".utf8))))
        let response = try await key.send(0x02, Harness.getAssertion(uv: true))
        #expect(response.ok)
        #expect(key.consent.asked.last?.purpose == .signIn(site: Harness.site, accounts: ["bob", "alice"]))
        #expect(response.body?[6] == true)
        #expect(response.body?[5] == nil)
        #expect(try Harness.verifies(response, with: alice.publicKey))
    }

    @Test func givesTheNextAssertionsToAPlatformThatPicks() async throws {
        let key = try Harness([.confirmed(account: nil), .confirmed(account: nil)])
        _ = try await key.send(0x01, Harness.makeCredential())
        _ = try await key.send(0x01, Harness.makeCredential(user: "bob", userID: Data("bob-id".utf8)))
        let first = try await key.send(0x02, Harness.getAssertion(up: false))
        #expect(first.body?[5] == 2)
        #expect(first.body?[4]?.map?["id"] == .bytes(Data("bob-id".utf8)))
        // Without user verification, a discoverable credential's names stay out (6.2.2 step 12).
        #expect(first.body?[4]?.map?["name"] == nil)
        let next = try await key.send(0x08)
        #expect(next.body?[4]?.map?["id"] == .bytes(Data("alice-id".utf8)))
        #expect(next.body?[5] == nil)
        #expect(try await key.send(0x08).status == 0x30)
        _ = try await key.send(0x02, Harness.getAssertion(up: false))
        key.clock.advance(by: .seconds(31))
        #expect(try await key.send(0x08).status == 0x30)
        _ = try await key.send(0x02, Harness.getAssertion(up: false))
        _ = try await key.send(0x04)
        #expect(try await key.send(0x08).status == 0x30)
    }

    // credProtect (12.1): level 3 only after user verification, level 2 only by its ID without it.
    @Test func protectsCredentialsAsTheSiteAsked() async throws {
        let key = try Harness([.confirmed(account: nil), .confirmed(account: nil), .confirmed(account: nil)])
        let response = try await key.send(0x01, Harness.makeCredential(extensions: CBOR.map([("credProtect", 3)])))
        let made = try Harness.made(response)
        #expect(made.authenticatorData[32] & 0x80 != 0)
        let extensions = try CBORDecoder.decode(made.authenticatorData.suffix(14))
        #expect(extensions == CBOR.map([("credProtect", 3)]))
        #expect(try await key.send(0x02, Harness.getAssertion(allowed: [made.id], up: false)).status == 0x2E)
        #expect(try await key.send(0x02, Harness.getAssertion(allowed: [made.id], uv: true)).ok)
        let second = Harness.makeCredential(
            user: "bob", userID: Data("b".utf8), extensions: CBOR.map([("credProtect", 2)]))
        let level2 = try Harness.made(try await key.send(0x01, second))
        #expect(try await key.send(0x02, Harness.getAssertion(up: false)).status == 0x2E)
        #expect(try await key.send(0x02, Harness.getAssertion(allowed: [level2.id], up: false)).ok)
    }

    // hmac-secret (12.5): the same salt gives the same secret, another with user verification than without.
    @Test func derivesSecretsForTheSalts() async throws {
        let key = try Harness(Array(repeating: .confirmed(account: nil), count: 4))
        let response = try await key.send(0x01, Harness.makeCredential(extensions: CBOR.map([("hmac-secret", true)])))
        let made = try Harness.made(response)
        #expect(try CBORDecoder.decode(made.authenticatorData.suffix(14)) == CBOR.map([("hmac-secret", true)]))
        let platform = Platform(kind: .two)
        let agreement = try await key.send(0x06, CBOR.map([(1, 2), (2, 2)]))
        let secret = try platform.secret(with: agreement.body?[1])
        let salt = Data(repeating: 7, count: 32)
        let encrypted = try #require(PinUvAuthProtocol.two.encrypt(secret, salt))
        let input: CBOR = CBOR.map([
            (
                "hmac-secret",
                CBOR.map([
                    (1, platform.coseKey), (2, .bytes(encrypted)),
                    (3, .bytes(PinUvAuthProtocol.two.authenticate(secret, encrypted))), (4, 2),
                ])
            )
        ])
        func output(uv: Bool) async throws -> Data {
            let assertion = try await key.send(0x02, Harness.getAssertion(uv: uv, extensions: input))
            #expect(assertion.ok)
            let data = try #require(assertion.body?[2]?.bytes)
            let map = try #require(try CBORDecoder.decode(data.dropFirst(37)).map)
            let encrypted = try #require(map["hmac-secret"]?.bytes)
            return try #require(PinUvAuthProtocol.two.decrypt(secret, encrypted))
        }
        let verified = try await output(uv: true)
        #expect(verified.count == 32)
        #expect(try await output(uv: true) == verified)
        #expect(try await output(uv: false) != verified)
        let silent = Harness.getAssertion(up: false, extensions: input)
        #expect(try await key.send(0x02, silent).status == 0x2B)
    }

    // MARK: - authenticatorCredentialManagement (6.8)

    @Test func letsThePlatformManageThePasskeys() async throws {
        let key = try Harness(Array(repeating: .confirmed(account: nil), count: 4))
        let alice = try Harness.made(try await key.send(0x01, Harness.makeCredential()))
        _ = try await key.send(0x01, Harness.makeCredential(site: "example.com"))
        let platform = Platform(kind: .two)
        let token = try #require(try await platform.token(from: key, permissions: 0x04, site: nil).token)
        #expect(key.consent.asked.last?.purpose == .manage)
        func manage(_ subcommand: UInt8, _ parameters: CBOR? = nil) async throws -> Harness.Response {
            let message = Data([subcommand]) + (parameters.map(CBOREncoder.encode) ?? Data())
            var entries: [(CBOR, CBOR)] = [
                (1, CBOR(Int(subcommand))), (3, 2), (4, .bytes(PinUvAuthProtocol.two.authenticate(token, message))),
            ]
            if let parameters { entries.append((2, parameters)) }
            return try await key.send(0x0A, CBOR.map(CBORMap(entries)))
        }
        let metadata = try await manage(0x01)
        #expect(metadata.body?[1] == 2)
        let sites = try await manage(0x02)
        #expect(sites.body?[3]?.map?["id"] == .text(Harness.site))
        #expect(sites.body?[5] == 2)
        #expect(try await key.send(0x0A, CBOR.map([(1, 3)])).body?[3]?.map?["id"] == "example.com")
        #expect(try await key.send(0x0A, CBOR.map([(1, 3)])).status == 0x30)
        let hash: CBOR = CBOR.map([(1, .bytes(Data(SHA256.hash(data: Data(Harness.site.utf8)))))])
        let credentials = try await manage(0x04, hash)
        #expect(credentials.body?[7]?.map?["id"] == .bytes(alice.id))
        #expect(credentials.body?[9] == 1)
        #expect(credentials.body?[0x0A] == 1)
        let descriptor: CBOR = CBOR.map([("id", .bytes(alice.id)), ("type", "public-key")])
        let renamed: CBOR = CBOR.map([
            (2, descriptor), (3, CBOR.map([("id", .bytes(Data("alice-id".utf8))), ("name", "al")])),
        ])
        #expect(try await manage(0x07, renamed).ok)
        #expect(try await manage(0x04, hash).body?[6]?.map?["name"] == "al")
        #expect(try await manage(0x06, CBOR.map([(2, descriptor)])).ok)
        #expect(try await manage(0x04, hash).status == 0x2E)
        #expect(try await key.send(0x02, Harness.getAssertion(allowed: [alice.id], up: false)).status == 0x2E)
        #expect(try await key.send(0x0A, CBOR.map([(1, 1)])).status == 0x36)
        #expect(try await key.send(0x0A, CBOR.map([(1, 9), (3, 2), (4, .bytes(Data(count: 32)))])).status == 0x3E)
        #expect(try await key.send(0x0A, CBOR.map([(1, 1), (3, 2), (4, .bytes(Data(count: 32)))])).status == 0x33)
    }

    // MARK: - authenticatorReset (6.6) and authenticatorSelection (6.9)

    @Test func erasesItsPasskeysOnlyWhenThePersonSaysSo() async throws {
        let key = try Harness([.confirmed(account: nil), .declined, .confirmed(account: nil)])
        let made = try Harness.made(try await key.send(0x01, Harness.makeCredential()))
        #expect(try await key.send(0x07).status == 0x27)
        #expect(try await key.send(0x02, Harness.getAssertion(allowed: [made.id], up: false)).ok)
        #expect(try await key.send(0x07).ok)
        #expect(key.consent.asked.last?.purpose == .erase)
        #expect(try await key.send(0x02, Harness.getAssertion(allowed: [made.id], up: false)).status == 0x2E)
        let reopened = try SecurityKeyHarness(enclave: key.enclave, storage: key.storage)
        #expect(try await reopened.send(0x02, Harness.getAssertion(allowed: [made.id], up: false)).status == 0x2E)
    }

    @Test func letsThePersonChooseTheKey() async throws {
        let key = try Harness([.confirmed(account: nil), .declined])
        #expect(try await key.send(0x0B).ok)
        #expect(try await key.send(0x0B).status == 0x27)
        async let waits = key.send(0x0B)
        try await key.timesOut()
        #expect(try await waits.status == 0x2F)
        #expect(key.consent.asked.map(\.purpose) == [.select, .select, .select])
    }

    // MARK: - Its passkeys at rest (ADR-0199)

    @Test func keepsItsPasskeysSealedForThisMacAlone() async throws {
        let key = try Harness([.confirmed(account: nil)])
        let made = try Harness.made(try await key.send(0x01, Harness.makeCredential()))
        let sealed = try #require(key.storage.data)
        #expect(sealed.range(of: Data("alice".utf8)) == nil)
        #expect(sealed.range(of: Data(Harness.site.utf8)) == nil)
        #expect(sealed.range(of: made.id) == nil)
        let reopened = try SecurityKeyHarness(enclave: key.enclave, storage: key.storage)
        let response = try await reopened.send(0x02, Harness.getAssertion(allowed: [made.id], up: false))
        #expect(try Harness.verifies(response, with: made.publicKey))
        // Another Mac's Secure Enclave opens nothing.
        #expect(throws: EnclaveKeyError.self) {
            try SecurityKeyHarness(enclave: FakeSecureEnclave(), storage: key.storage)
        }
        #expect(throws: SecurityKeyStoreError.self) {
            try SecurityKeyHarness(storage: FakeSecurityKeyStorage(Data("{}".utf8)))
        }
    }

    // A new key makes its Secure Enclave key and file at the start, so a Mac without one stops the start there.
    @Test func makesItsSealedFileAtTheStart() async throws {
        let key = try Harness()
        #expect(key.storage.writes == 1 && key.enclave.made == 1)
        let reopened = try SecurityKeyHarness(enclave: key.enclave, storage: key.storage)
        #expect(reopened.storage.writes == 1 && reopened.enclave.made == 1)
        #expect(try await reopened.send(0x02, Harness.getAssertion(up: false)).status == 0x2E)
        let without = FakeSecureEnclave()
        without.makeUnavailable()
        #expect(throws: EnclaveKeyError.unavailable) { try SecurityKeyHarness(enclave: without) }
    }

    // The sheet shows the guest's words as text, shortened and without control characters.
    @Test func showsTheGuestsWordsShort() async throws {
        let key = try Harness([.confirmed(account: nil)])
        let long = String(repeating: "a", count: 100) + ".example"
        _ = try await key.send(
            0x01, Harness.makeCredential(user: "eve\u{202E}\u{0007}x", site: long, rk: false, uv: nil))
        guard case .register(let site, let account) = key.consent.asked.first?.purpose else {
            Issue.record("no question")
            return
        }
        #expect(site.count == SecurityKey.shownLength && site.hasSuffix("…"))
        #expect(account == "evex")
    }
}
