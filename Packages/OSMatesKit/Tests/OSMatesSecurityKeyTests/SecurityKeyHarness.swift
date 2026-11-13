import CryptoKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesSecurityKey

// An authenticator with a fake Secure Enclave, a fake person and a clock the test moves.
struct SecurityKeyHarness {
    let enclave: FakeSecureEnclave
    let storage: FakeSecurityKeyStorage
    let consent: FakeSecurityKeyConsent
    let clock: ManualClock
    let key: SecurityKeyAuthenticator
    static let machine = "win11"
    static let site = "webauthn.io"
    static let clientDataHash = Data(SHA256.hash(data: Data("client data".utf8)))

    init(
        _ answers: [SecurityKeyAnswer] = [], enclave: FakeSecureEnclave = FakeSecureEnclave(),
        storage: FakeSecurityKeyStorage = FakeSecurityKeyStorage()
    ) throws {
        let clock = ManualClock()
        self.enclave = enclave
        self.storage = storage
        self.clock = clock
        consent = FakeSecurityKeyConsent(answers)
        key = try SecurityKeyAuthenticator(
            machine: Self.machine, enclave: enclave, consent: consent, storage: storage,
            time: SecurityKeyTime(now: { clock.now.offset }, sleep: { try await clock.sleep(for: $0) }))
    }

    struct Response {
        var status: UInt8
        var body: CBORMap?

        var ok: Bool { status == 0 }
    }

    func send(_ command: UInt8, _ parameters: CBOR? = nil) async throws -> Response {
        let request = Data([command]) + (parameters.map(CBOREncoder.encode) ?? Data())
        return try await raw(request)
    }

    func raw(_ request: Data) async throws -> Response {
        let response = await key.handle(request) { _ in }
        let status = try #require(response.first)
        let body = response.count > 1 ? try CBORDecoder.decode(response.dropFirst()).map : nil
        return Response(status: status, body: body)
    }

    // Lets the person's answer wait until the key's own timer runs out.
    func timesOut() async throws {
        try await waitFor { consent.isAsking && clock.sleepers > 0 }
        clock.advance(by: SecurityKey.answerTime)
    }

    func waitFor(_ condition: @escaping @Sendable () -> Bool) async throws {
        for _ in 0..<2000 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(2))
        }
        Issue.record("the condition did not come")
    }

    // authenticatorMakeCredential's parameters (CTAP 2.1, 6.1).
    static func makeCredential(
        user: String = "alice", userID: Data = Data("alice-id".utf8), site: String = site, rk: Bool? = true,
        uv: Bool? = true, up: Bool? = nil, excluded: [Data] = [], extensions: CBOR? = nil,
        pinUvAuth: (Data, Int)? = nil,
        algorithms: [Int] = [-7, -257]
    ) -> CBOR {
        var options: [(CBOR, CBOR)] = []
        if let rk { options.append(("rk", .bool(rk))) }
        if let uv { options.append(("uv", .bool(uv))) }
        if let up { options.append(("up", .bool(up))) }
        var entries: [(CBOR, CBOR)] = [
            (1, .bytes(clientDataHash)), (2, CBOR.map([("id", .text(site)), ("name", "WebAuthn.io")])),
            (3, CBOR.map([("id", .bytes(userID)), ("name", .text(user)), ("displayName", .text(user.capitalized))])),
            (4, .array(algorithms.map { CBOR.map([("alg", CBOR($0)), ("type", "public-key")]) })),
        ]
        if !excluded.isEmpty {
            entries.append((5, .array(excluded.map { CBOR.map([("id", .bytes($0)), ("type", "public-key")]) })))
        }
        if let extensions { entries.append((6, extensions)) }
        if !options.isEmpty { entries.append((7, CBOR.map(CBORMap(options)))) }
        if let (parameter, kind) = pinUvAuth {
            entries.append((8, .bytes(parameter)))
            entries.append((9, CBOR(kind)))
        }
        return CBOR.map(CBORMap(entries))
    }

    // authenticatorGetAssertion's parameters (6.2).
    static func getAssertion(
        site: String = site, allowed: [Data]? = nil, uv: Bool? = nil, up: Bool? = nil, extensions: CBOR? = nil,
        pinUvAuth: (Data, Int)? = nil
    ) -> CBOR {
        var entries: [(CBOR, CBOR)] = [(1, .text(site)), (2, .bytes(clientDataHash))]
        if let allowed {
            entries.append((3, .array(allowed.map { CBOR.map([("id", .bytes($0)), ("type", "public-key")]) })))
        }
        if let extensions { entries.append((4, extensions)) }
        var options: [(CBOR, CBOR)] = []
        if let uv { options.append(("uv", .bool(uv))) }
        if let up { options.append(("up", .bool(up))) }
        if !options.isEmpty { entries.append((5, CBOR.map(CBORMap(options)))) }
        if let (parameter, kind) = pinUvAuth {
            entries.append((6, .bytes(parameter)))
            entries.append((7, CBOR(kind)))
        }
        return CBOR.map(CBORMap(entries))
    }

    struct Made {
        var id: Data
        var publicKey: P256.Signing.PublicKey
        var authenticatorData: Data
    }

    // The credential ID and public key in a makeCredential response's authenticator data (WebAuthn 6.5.1).
    static func made(_ response: Response) throws -> Made {
        let body = try #require(response.body)
        let data = try #require(body[2]?.bytes)
        let length = Int(data[53]) << 8 | Int(data[54])
        let id = data[55..<(55 + length)]
        let rest = data[(55 + length)...]
        let cose = try #require(try CBORDecoder.decodePrefix(Data(rest)).map)
        let x963 = Data([4]) + cose[-2]!.bytes! + cose[-3]!.bytes!
        return Made(
            id: Data(id), publicKey: try P256.Signing.PublicKey(x963Representation: x963), authenticatorData: data)
    }

    static func verifies(_ response: Response, with key: P256.Signing.PublicKey) throws -> Bool {
        let body = try #require(response.body)
        let data = try #require(body[2]?.bytes)
        let signature = try P256.Signing.ECDSASignature(derRepresentation: try #require(body[3]?.bytes))
        return key.isValidSignature(signature, for: data + clientDataHash)
    }
}

// A platform's side of a PIN/UV auth protocol (CTAP 2.1, 6.5.4): its key agreement key and the shared secret.
struct Platform {
    let kind: PinUvAuthProtocol
    let key = P256.KeyAgreement.PrivateKey()

    var coseKey: CBOR { COSE.ec2(key.publicKey.x963Representation, algorithm: COSE.ecdhES256) }

    func secret(with authenticatorKey: CBOR?) throws -> Data {
        let peer = try COSE.agreementKey(authenticatorKey)
        return try kind.sharedSecret(key, peer: peer)
    }

    // getKeyAgreement, then getPinUvAuthTokenUsingUvWithPermissions: the token in the clear.
    func token(
        from harness: SecurityKeyHarness, permissions: Int, site: String? = SecurityKeyHarness.site
    ) async throws -> (status: UInt8, token: Data?) {
        let agreement = try await harness.send(0x06, CBOR.map([(1, CBOR(kind.rawValue)), (2, 2)]))
        let secret = try secret(with: agreement.body?[1])
        var parameters: [(CBOR, CBOR)] = [(1, CBOR(kind.rawValue)), (2, 6), (3, coseKey), (9, CBOR(permissions))]
        if let site { parameters.append((0x0A, .text(site))) }
        let response = try await harness.send(0x06, CBOR.map(CBORMap(parameters)))
        guard response.ok else { return (response.status, nil) }
        let encrypted = try #require(response.body?[2]?.bytes)
        return (response.status, kind.decrypt(secret, encrypted))
    }
}

extension CBORDecoder {
    // The first item of `data`, for the COSE key at the end of attested credential data.
    static func decodePrefix(_ data: Data) throws -> CBOR {
        for end in stride(from: data.count, through: 1, by: -1) {
            if let value = try? decode(data.prefix(end)) { return value }
        }
        throw CBORDecodingError.invalid
    }
}
