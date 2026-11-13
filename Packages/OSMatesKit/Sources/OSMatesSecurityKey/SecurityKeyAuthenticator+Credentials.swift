import CryptoKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import os

// authenticatorMakeCredential (CTAP 2.1, 6.1.2), authenticatorGetAssertion (6.2.2) and authenticatorGetNextAssertion
// (6.3), step by step.
extension SecurityKeyAuthenticator {
    static let userPresent: UInt8 = 0x01
    static let userVerified: UInt8 = 0x04
    static let attestedCredential: UInt8 = 0x40
    static let extensionData: UInt8 = 0x80

    func makeCredential(_ parameters: CBORMap, waiting: @escaping @Sendable (Bool) -> Void) async throws(CTAPStatus)
        -> CBOR
    {
        let clientDataHash = try CTAPRequest.clientDataHash(parameters[0x01])
        let party = try CTAPRequest.party(parameters[0x02])
        let user = try CTAPRequest.user(parameters[0x03])
        let excluded = try CTAPRequest.descriptors(parameters[0x05]) ?? []
        let extensions = try CTAPRequest.map(parameters[0x06])
        let options = try CTAPRequest.options(parameters[0x07])
        let pinUvAuthParam = try CTAPRequest.bytes(parameters[0x08])
        let account = user.name ?? user.displayName
        // 1: a platform asking which key the person means.
        if pinUvAuthParam?.isEmpty == true {
            throw try await chosenForPin(waiting: waiting)
        }
        // 2.
        let pinProtocol = try CTAPRequest.pinProtocol(parameters[0x09], for: pinUvAuthParam)
        // 3.
        guard try CTAPRequest.choosesES256(parameters[0x04]) else { throw .unsupportedAlgorithm }
        // 5.
        let uv = pinUvAuthParam == nil && options.uv == true
        let rk = options.rk ?? false
        if options.up == false { throw .invalidOption }
        // 7: makeCredUvNotRqd is true, and the key always has its built-in user verification.
        if !uv, pinUvAuthParam == nil, rk { throw .operationDenied }
        // 9: no enterprise attestation.
        if parameters[0x0A] != nil { throw .invalidParameter }
        var flags: UInt8 = 0
        var interacted = false
        // 10 and 11.
        if rk || uv || pinUvAuthParam != nil {
            if let pinUvAuthParam, let pinProtocol {
                guard verifyToken(pinProtocol, clientDataHash, pinUvAuthParam),
                    token.permissions.contains(.makeCredential), token.site == nil || token.site == party.id,
                    userVerifiedFlag
                else { throw .pinAuthInvalid }
                flags |= Self.userVerified
                token.site = party.id
            } else if uv {
                try await verifyForCommand(
                    .register(site: SecurityKey.shown(party.id), account: account.map(SecurityKey.shown)),
                    waiting: waiting)
                flags |= Self.userVerified
                interacted = true
            }
        }
        // 12.
        for id in excluded {
            guard let found = credential(id, site: party.id) else { continue }
            guard found.protection != 3 || flags & Self.userVerified != 0 else { continue }
            let present = pinUvAuthParam != nil ? userPresentFlag : interacted
            if !present {
                // Whatever the answer, the site learns only that the key has a passkey for it.
                _ = try await ask(.alreadyRegistered(site: SecurityKey.shown(party.id)), waiting: waiting)
            }
            throw .credentialExcluded
        }
        // 13 and 14.
        if !interacted {
            if pinUvAuthParam == nil || !userPresentFlag {
                try await presence(
                    .register(site: SecurityKey.shown(party.id), account: account.map(SecurityKey.shown)),
                    waiting: waiting)
            }
            consumeToken()
        }
        flags |= Self.userPresent
        // 15.
        var outputs: [(CBOR, CBOR)] = []
        var protection = 1
        if let extensions {
            if let requested = extensions["credProtect"] {
                guard let level = requested.integer, (1...3).contains(level) else { throw .invalidParameter }
                protection = level
                outputs.append(("credProtect", CBOR(level)))
            }
            if let requested = extensions["hmac-secret"] {
                guard let on = requested.bool else { throw .cborUnexpectedType }
                if on {
                    outputs.append(("hmac-secret", true))
                }
            }
        }
        // 16 and 17.
        var credentials = records.credentials
        if rk {
            credentials.removeAll { $0.discoverable && $0.site == party.id && $0.userID == user.id }
        }
        guard credentials.count < Self.credentialLimit else { throw .keyStoreFull }
        let key: EnclaveKey
        do {
            key = try enclave.makeSigningKey()
        } catch {
            Self.logger.error("The security key made no passkey: \(String(describing: error), privacy: .public)")
            throw .other
        }
        records.made += 1
        let made = StoredCredential(
            id: randomBytes(Self.credentialIDLength), site: party.id, siteName: party.name, userID: user.id,
            userName: user.name, displayName: user.displayName, key: key.data, publicKey: key.publicKey,
            discoverable: rk, protection: protection, hmacWithVerification: randomBytes(32),
            hmacWithoutVerification: randomBytes(32), made: records.made)
        records.credentials = credentials + [made]
        try save()
        // 18 and 19: attestation `none`.
        if !outputs.isEmpty {
            flags |= Self.extensionData
        }
        let attested =
            Self.aaguidBytes + Data([UInt8(made.id.count >> 8), UInt8(made.id.count & 0xFF)]) + made.id
            + CBOREncoder.encode(COSE.ec2(made.publicKey, algorithm: COSE.es256))
        let data = Self.authenticatorData(
            site: party.id, flags: flags | Self.attestedCredential, attested: attested,
            extensions: outputs.isEmpty ? nil : CBOR.map(CBORMap(outputs)))
        return CBOR.map([(0x01, "none"), (0x02, .bytes(data)), (0x03, CBOR.map([:]))])
    }

    func getAssertion(_ parameters: CBORMap, waiting: @escaping @Sendable (Bool) -> Void) async throws(CTAPStatus)
        -> CBOR
    {
        let site = try CTAPRequest.site(parameters[0x01])
        let clientDataHash = try CTAPRequest.clientDataHash(parameters[0x02])
        let allowed = try CTAPRequest.descriptors(parameters[0x03])
        let extensions = try CTAPRequest.map(parameters[0x04])
        let options = try CTAPRequest.options(parameters[0x05])
        let pinUvAuthParam = try CTAPRequest.bytes(parameters[0x06])
        let shownSite = SecurityKey.shown(site)
        // 1.
        if pinUvAuthParam?.isEmpty == true {
            throw try await chosenForPin(waiting: waiting)
        }
        // 2.
        let pinProtocol = try CTAPRequest.pinProtocol(parameters[0x07], for: pinUvAuthParam)
        // 4.
        let uv = pinUvAuthParam == nil && options.uv == true
        if options.rk != nil { throw .unsupportedOption }
        let up = options.up ?? true
        let hmacSecret = try extensions.flatMap { extensions throws(CTAPStatus) in
            try HMACSecret.request(extensions["hmac-secret"])
        }
        if hmacSecret != nil, !up { throw .unsupportedOption }
        let allowList = allowed.flatMap { $0.isEmpty ? nil : $0 }
        // With an allow list, its credentials; without one, the discoverable ones, newest first (7 and 11).
        func applicable(verified: Bool) -> [StoredCredential] {
            let located =
                allowList.map { list in list.compactMap { credential($0, site: site) } }
                ?? records.credentials.filter { $0.discoverable && $0.site == site }.sorted { $0.made > $1.made }
            return located.filter { found in
                found.protection != 3 && (found.protection != 2 || allowList != nil) || verified
            }
        }
        // The Mac's sheet is the key's display: with up or uv and several discoverable credentials, the person picks.
        let picks = allowList == nil && (up || uv)
        var flags: UInt8 = 0
        var interacted = false
        var picked: Int?
        // 6.
        if let pinUvAuthParam, let pinProtocol {
            guard verifyToken(pinProtocol, clientDataHash, pinUvAuthParam), userVerifiedFlag,
                token.permissions.contains(.getAssertion), token.site == nil || token.site == site
            else { throw .pinAuthInvalid }
            flags |= Self.userVerified
            token.site = site
        } else if uv {
            let names = applicable(verified: true).map(\.accountName)
            picked = try await verifyForCommand(.signIn(site: shownSite, accounts: names), waiting: waiting)
            flags |= Self.userVerified
            interacted = true
        }
        // 7 and 8.
        let credentials = applicable(verified: flags & Self.userVerified != 0)
        guard !credentials.isEmpty else { throw .noCredentials }
        // 9.
        if interacted {
            flags |= Self.userPresent
        } else if up {
            if pinUvAuthParam == nil || !userPresentFlag {
                picked = try await presence(
                    .signIn(site: shownSite, accounts: credentials.map(\.accountName)), waiting: waiting)
            }
            flags |= Self.userPresent
            consumeToken()
        }
        // 11.
        var chosen = credentials[0]
        var numberOfCredentials: Int?
        var userSelected = false
        if allowList == nil, credentials.count > 1 {
            if picks {
                if picked == nil {
                    picked = try await presence(
                        .signIn(site: shownSite, accounts: credentials.map(\.accountName)), waiting: waiting)
                }
                guard let index = picked, credentials.indices.contains(index) else { throw .operationDenied }
                chosen = credentials[index]
                userSelected = true
            } else {
                numberOfCredentials = credentials.count
                nextAssertions = NextAssertions(
                    credentials: credentials, next: 1, clientDataHash: clientDataHash, flags: flags, at: time.now())
            }
        }
        // 10.
        let outputs = try hmacSecret.map { request throws(CTAPStatus) in
            try HMACSecret.output(request, for: chosen, verified: flags & Self.userVerified != 0, agreement: agreement)
        }
        return try assertion(
            chosen, clientDataHash: clientDataHash, flags: flags,
            extensions: outputs.map { CBOR.map([("hmac-secret", .bytes($0))]) },
            numberOfCredentials: numberOfCredentials, userSelected: userSelected)
    }

    func getNextAssertion() throws(CTAPStatus) -> CBOR {
        guard var pending = nextAssertions, pending.next < pending.credentials.count,
            time.now() - pending.at <= Self.followLimit
        else {
            nextAssertions = nil
            throw .notAllowed
        }
        let chosen = pending.credentials[pending.next]
        pending.next += 1
        pending.at = time.now()
        nextAssertions = pending
        return try assertion(chosen, clientDataHash: pending.clientDataHash, flags: pending.flags)
    }

    // The signature over the authenticator data and the client data's hash, by the credential's Secure Enclave key.
    // The key keeps no signature counter, so the count is 0 (WebAuthn 6.1.1).
    private func assertion(
        _ chosen: StoredCredential, clientDataHash: Data, flags: UInt8, extensions: CBOR? = nil,
        numberOfCredentials: Int? = nil, userSelected: Bool = false
    ) throws(CTAPStatus) -> CBOR {
        let data = Self.authenticatorData(
            site: chosen.site, flags: flags | (extensions == nil ? 0 : Self.extensionData), extensions: extensions)
        let signature: Data
        do {
            signature = try enclave.signature(for: data + clientDataHash, with: chosen.key)
        } catch {
            Self.logger.error("The security key did not sign: \(String(describing: error), privacy: .public)")
            throw .other
        }
        var response: [(CBOR, CBOR)] = [
            (0x01, CBOR.map([("id", .bytes(chosen.id)), ("type", "public-key")])), (0x02, .bytes(data)),
            (0x03, .bytes(signature)),
        ]
        // A discoverable credential's user ID; its names only after user verification (6.2.2 step 12).
        if chosen.discoverable {
            var user: [(CBOR, CBOR)] = [("id", .bytes(chosen.userID))]
            if flags & Self.userVerified != 0 {
                if let name = chosen.userName { user.append(("name", .text(name))) }
                if let name = chosen.displayName { user.append(("displayName", .text(name))) }
            }
            response.append((0x04, CBOR.map(CBORMap(user))))
        }
        if let numberOfCredentials {
            response.append((0x05, CBOR(numberOfCredentials)))
        }
        if userSelected {
            response.append((0x06, true))
        }
        return CBOR.map(CBORMap(response))
    }

    // WebAuthn 6.1: rpIdHash, flags, signCount, then attested credential data and extensions when there are some.
    static func authenticatorData(site: String, flags: UInt8, attested: Data? = nil, extensions: CBOR? = nil) -> Data {
        Data(SHA256.hash(data: Data(site.utf8))) + Data([flags, 0, 0, 0, 0]) + (attested ?? Data())
            + (extensions.map(CBOREncoder.encode) ?? Data())
    }

    // 6.1.2 and 6.2.2 step 1: the person's answer picks this key, which has no PIN.
    func chosenForPin(waiting: @escaping @Sendable (Bool) -> Void) async throws(CTAPStatus) -> CTAPStatus {
        guard case .confirmed = try await ask(.select, waiting: waiting) else { return .operationDenied }
        return .pinNotSet
    }

    // performBuiltInUv for the "uv" option (6.1.2 step 11.2, 6.2.2 step 6.2), and the account picked.
    @discardableResult
    func verifyForCommand(
        _ purpose: SecurityKeyQuestion.Purpose, waiting: @escaping @Sendable (Bool) -> Void
    ) async throws(CTAPStatus) -> Int? {
        guard records.verificationsLeft > 0 else { throw .pinBlocked }
        let (answer, account) = try await verify(purpose, waiting: waiting)
        switch answer {
        case .confirmed: return account
        case .timedOut: throw .userActionTimeout
        case .notVerified where records.verificationsLeft <= 0: throw .pinBlocked
        case .notVerified, .declined: throw .operationDenied
        }
    }

    // User presence (6.1.2 step 14, 6.2.2 step 9): a refusal and a timeout alike deny.
    @discardableResult
    func presence(
        _ purpose: SecurityKeyQuestion.Purpose, waiting: @escaping @Sendable (Bool) -> Void
    ) async throws(CTAPStatus) -> Int? {
        guard case .confirmed(let account) = try await ask(purpose, waiting: waiting) else { throw .operationDenied }
        return account
    }
}
