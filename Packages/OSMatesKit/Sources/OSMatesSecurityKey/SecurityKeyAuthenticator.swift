import CryptoKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import os

// A CTAP 2.1 authenticator (CTAP 2.1, 6) whose user presence and built-in user verification are the person's answer on
// the Mac, and whose credentials are Secure Enclave keys sealed in the machine's bundle (ADR-0199). The Mac's sheet is
// the key's display: it names the site and the account, and the person picks an account there.
public actor SecurityKeyAuthenticator: CTAPCommandHandler {
    // OSMates' own AAGUID, which no attestation vouches for: the key's attestation is `none`.
    static let aaguidBytes = Data([
        0x6E, 0x2B, 0x6D, 0x0A, 0x6A, 0x3F, 0x4F, 0x3C, 0x9D, 0x0E, 0x0B, 0x5B, 0x1C, 0x7A, 0x6F, 0x21,
    ])
    // maxUvRetries (6.5.2.2).
    static let maximumVerifications = 8
    // Credentials the key holds at most, discoverable or not.
    static let credentialLimit = 500
    static let listLimit = 16
    static let credentialIDLength = 32
    static let largestSite = 256
    static let largestUserID = 64
    // Names are kept to 64 bytes, as WebAuthn lets an authenticator do.
    static let largestName = 64
    // The pinUvAuthToken's limits for USB (6.5.2.1).
    static let firstUseLimit = Duration.seconds(30)
    static let presenceLimit = Duration.seconds(30)
    static let tokenLife = Duration.seconds(600)
    // A stateful command follows its first within this (6, 6.3).
    static let followLimit = Duration.seconds(30)
    // USER_VERIFY_FINGERPRINT_INTERNAL | USER_VERIFY_PASSCODE_INTERNAL (FIDO Registry, 3.1): Touch ID or the password.
    static let verificationModality = 0x02 | 0x04

    struct Permissions: OptionSet, Hashable {
        let rawValue: Int
        static let makeCredential = Permissions(rawValue: 0x01)
        static let getAssertion = Permissions(rawValue: 0x02)
        static let credentialManagement = Permissions(rawValue: 0x04)
        static let bioEnrollment = Permissions(rawValue: 0x08)
        static let largeBlobWrite = Permissions(rawValue: 0x10)
        static let configuration = Permissions(rawValue: 0x20)
    }

    // The pinUvAuthToken's state (6.5.2.1), one for every protocol.
    struct Token {
        var inUse = false
        var permissions: Permissions = []
        var site: String?
        var started = Duration.zero
        var used = false
        var userPresent = false
        var userVerified = false
        var serial = 0
    }

    struct NextAssertions {
        var credentials: [StoredCredential]
        var next: Int
        var clientDataHash: Data
        var flags: UInt8
        var at: Duration
    }

    enum Enumeration {
        case sites([String], next: Int, at: Duration, token: Int)
        case credentials([StoredCredential], next: Int, at: Duration, token: Int)
    }

    static let logger = Logger(subsystem: "com.osmates.OSMates", category: "security-key")

    let machine: String
    let enclave: any SecureEnclaveKeys
    let consent: any SecurityKeyConsent
    let storage: any SecurityKeyStorage
    let time: SecurityKeyTime
    var records: KeyRecords
    var enclaveKey: EnclaveKey?
    var agreement: [PinUvAuthProtocol: P256.KeyAgreement.PrivateKey]
    var tokens: [PinUvAuthProtocol: Data]
    var token = Token()
    var nextAssertions: NextAssertions?
    var enumeration: Enumeration?

    // Reads the sealed credentials, which only this Mac's Secure Enclave opens. A key without a file makes its Secure
    // Enclave key and seals an empty file now, so that a worker that can't use the Secure Enclave stops the start
    // rather than every registration. At power-up each PIN/UV auth protocol makes its key and token (6.5.5.1).
    public init(
        machine: String, enclave: any SecureEnclaveKeys, consent: any SecurityKeyConsent,
        storage: any SecurityKeyStorage, time: SecurityKeyTime = .continuous
    ) throws {
        self.machine = machine
        self.enclave = enclave
        self.consent = consent
        self.storage = storage
        self.time = time
        agreement = Dictionary(
            uniqueKeysWithValues: PinUvAuthProtocol.allCases.map { ($0, P256.KeyAgreement.PrivateKey()) })
        tokens = Dictionary(uniqueKeysWithValues: PinUvAuthProtocol.allCases.map { ($0, randomBytes(32)) })
        guard let data = try storage.read() else {
            let key = try enclave.makeAgreementKey()
            let sealed = try SealedCredentials.seal(KeyRecords(), enclaveKey: key)
            // The Secure Enclave opens what it sealed, or the key would lose every passkey it makes.
            _ = try sealed.open(with: enclave)
            try storage.write(try sealed.encoded())
            enclaveKey = key
            records = KeyRecords()
            return
        }
        let sealed: SealedCredentials
        do {
            sealed = try SealedCredentials.decoded(data)
        } catch let error as SecurityKeyStoreError {
            throw error
        } catch {
            throw SecurityKeyStoreError.damaged("its file is not one the key wrote")
        }
        do {
            let opened = try sealed.open(with: enclave)
            enclaveKey = sealed.enclave
            records = opened
        } catch let error as EnclaveKeyError {
            throw error
        } catch {
            throw SecurityKeyStoreError.damaged("this Mac's Secure Enclave doesn't open them")
        }
    }

    // The status byte, then the response's CBOR when there is one.
    public func handle(_ request: Data, waiting: @escaping @Sendable (Bool) -> Void) async -> Data {
        guard let code = request.first else { return Data([CTAPStatus.invalidLength.rawValue]) }
        do {
            guard let command = CTAPCommand(rawValue: code) else { throw CTAPStatus.invalidCommand }
            // A stateful command keeps its state only while it follows its first with nothing between (6).
            if command != .getNextAssertion {
                nextAssertions = nil
            }
            if command != .credentialManagement {
                enumeration = nil
            }
            let body = request.dropFirst()
            let response: CBOR?
            switch command {
            case .getInfo: response = info()
            case .makeCredential: response = try await makeCredential(try Self.parameters(body), waiting: waiting)
            case .getAssertion: response = try await getAssertion(try Self.parameters(body), waiting: waiting)
            case .getNextAssertion: response = try getNextAssertion()
            case .clientPIN: response = try await clientPIN(try Self.parameters(body), waiting: waiting)
            case .reset: response = try await reset(waiting: waiting)
            case .credentialManagement: response = try credentialManagement(try Self.parameters(body))
            case .selection: response = try await selection(waiting: waiting)
            }
            return Data([CTAPStatus.ok.rawValue]) + (response.map(CBOREncoder.encode) ?? Data())
        } catch let status as CTAPStatus {
            return Data([status.rawValue])
        } catch {
            Self.logger.error("The security key failed: \(String(describing: error), privacy: .public)")
            return Data([CTAPStatus.other.rawValue])
        }
    }

    // A command's parameters: a CBOR map in the canonical form (8).
    static func parameters(_ body: Data) throws(CTAPStatus) -> CBORMap {
        guard !body.isEmpty else { throw .missingParameter }
        let value: CBOR
        do {
            value = try CBORDecoder.decode(body)
        } catch {
            throw .invalidCBOR
        }
        guard let map = value.map else { throw .cborUnexpectedType }
        return map
    }

    // MARK: - authenticatorGetInfo (6.4)

    func info() -> CBOR {
        let options: CBOR = CBOR.map([
            ("rk", true), ("up", true), ("uv", true), ("plat", false), ("credMgmt", true), ("pinUvAuthToken", true),
            ("makeCredUvNotRqd", true),
        ])
        return CBOR.map([
            (0x01, .array(["FIDO_2_0", "FIDO_2_1"])),
            (0x02, .array(["credProtect", "hmac-secret"])),
            (0x03, .bytes(Self.aaguidBytes)),
            (0x04, options),
            (0x05, CBOR(CTAPHIDDevice.largestMessage)),
            (0x06, .array(PinUvAuthProtocol.preferred.map { CBOR($0.rawValue) })),
            (0x07, CBOR(Self.listLimit)),
            (0x08, CBOR(Self.credentialIDLength)),
            (0x09, .array(["usb"])),
            (0x0A, .array([CBOR.map([("alg", CBOR(COSE.es256)), ("type", "public-key")])])),
            // One sheet is one attempt; Touch ID and the password retry within it.
            (0x11, 1),
            (0x12, CBOR(Self.verificationModality)),
            (0x14, CBOR(max(0, Self.credentialLimit - records.credentials.count))),
        ])
    }

    // MARK: - authenticatorReset (6.6) and authenticatorSelection (6.9)

    // The sheet is the key's display, which asks before every passkey goes; the ten seconds after power-up apply to
    // keys without one.
    func reset(waiting: @escaping @Sendable (Bool) -> Void) async throws(CTAPStatus) -> CBOR? {
        switch try await ask(.erase, waiting: waiting) {
        case .confirmed:
            records = KeyRecords(made: records.made)
            try save()
            stopUsingToken()
            return nil
        case .timedOut: throw .userActionTimeout
        case .declined, .notVerified: throw .operationDenied
        }
    }

    func selection(waiting: @escaping @Sendable (Bool) -> Void) async throws(CTAPStatus) -> CBOR? {
        switch try await ask(.select, waiting: waiting) {
        case .confirmed: return nil
        case .timedOut: throw .userActionTimeout
        case .declined, .notVerified: throw .operationDenied
        }
    }

    // MARK: - The person

    // The question on the Mac, for SecurityKey.answerTime at most; keepalives say the key waits meanwhile. A
    // CTAPHID_CANCEL takes it away.
    func ask(
        _ purpose: SecurityKeyQuestion.Purpose, waiting: @escaping @Sendable (Bool) -> Void
    ) async throws(CTAPStatus) -> SecurityKeyAnswer {
        let question = SecurityKeyQuestion(machine: machine, purpose: purpose)
        let (consent, time) = (consent, time)
        waiting(true)
        defer { waiting(false) }
        let answer = await withTaskGroup(of: SecurityKeyAnswer?.self) { group in
            group.addTask { await consent.ask(question) }
            group.addTask {
                do {
                    try await time.sleep(SecurityKey.answerTime)
                    return .timedOut
                } catch {
                    return nil
                }
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        if Task.isCancelled { throw .keepaliveCancel }
        return answer ?? .timedOut
    }

    // performBuiltInUv (6.5.3.1): one sheet, whose Touch ID or password retries within it. A failed verification
    // counts; a refusal or a timeout does not, as nothing was matched.
    func verify(
        _ purpose: SecurityKeyQuestion.Purpose, waiting: @escaping @Sendable (Bool) -> Void
    ) async throws(CTAPStatus) -> (answer: SecurityKeyAnswer, account: Int?) {
        let answer = try await ask(purpose, waiting: waiting)
        switch answer {
        case .confirmed(let account):
            if records.verificationsLeft != Self.maximumVerifications {
                records.verificationsLeft = Self.maximumVerifications
                try save()
            }
            return (answer, account)
        case .notVerified:
            records.verificationsLeft = max(0, records.verificationsLeft - 1)
            try save()
            return (answer, nil)
        case .declined, .timedOut:
            return (answer, nil)
        }
    }

    // MARK: - The pinUvAuthToken (6.5.3.2)

    // pinUvAuthTokenUsageTimerObserver, run whenever the token is looked at.
    func observeToken() {
        guard token.inUse else { return }
        let elapsed = time.now() - token.started
        if elapsed >= Self.presenceLimit {
            token.userPresent = false
        }
        if elapsed >= Self.tokenLife || (!token.used && elapsed >= Self.firstUseLimit) {
            stopUsingToken()
        }
    }

    func beginUsingToken(userIsPresent: Bool, permissions: Permissions, site: String?) {
        for kind in PinUvAuthProtocol.allCases {
            tokens[kind] = randomBytes(32)
        }
        let serial = token.serial + 1
        token = Token(
            inUse: true, permissions: permissions, site: site, started: time.now(), userPresent: userIsPresent,
            userVerified: true, serial: serial)
    }

    func stopUsingToken() {
        token = Token(serial: token.serial + 1)
    }

    // verify(pinUvAuthToken, message, signature): the token in use only.
    func verifyToken(_ kind: PinUvAuthProtocol, _ message: Data, _ signature: Data) -> Bool {
        observeToken()
        guard token.inUse, let key = tokens[kind], kind.verify(key, message, signature) else { return false }
        token.used = true
        return true
    }

    var userPresentFlag: Bool {
        observeToken()
        return token.inUse && token.userPresent
    }

    var userVerifiedFlag: Bool {
        observeToken()
        return token.inUse && token.userVerified
    }

    // A test of user presence consumes the token's cached presence, verification and permissions, but lbw.
    func consumeToken() {
        guard token.inUse else { return }
        token.userPresent = false
        token.userVerified = false
        token.permissions = token.permissions.intersection(.largeBlobWrite)
    }

    // MARK: - Records

    func save() throws(CTAPStatus) {
        do {
            let key = try enclaveKey ?? enclave.makeAgreementKey()
            enclaveKey = key
            try storage.write(try SealedCredentials.seal(records, enclaveKey: key).encoded())
        } catch {
            Self.logger.error(
                "The security key's passkeys were not saved: \(String(describing: error), privacy: .public)")
            throw .other
        }
    }

    func credential(_ id: Data, site: String) -> StoredCredential? {
        records.credentials.first { $0.id == id && $0.site == site }
    }
}
