import CryptoKit
import Foundation
import OSMatesDomain

// authenticatorClientPIN (CTAP 2.1, 6.5.5) for built-in user verification only, and authenticatorCredentialManagement
// (6.8) over the discoverable credentials.
extension SecurityKeyAuthenticator {
    enum PinSubcommand: UInt64 {
        case getKeyAgreement = 0x02
        case getPinUvAuthTokenUsingUvWithPermissions = 0x06
        case getUVRetries = 0x07
    }

    enum ManagementSubcommand: UInt64 {
        case getCredsMetadata = 0x01
        case enumerateRPsBegin = 0x02
        case enumerateRPsGetNextRP = 0x03
        case enumerateCredentialsBegin = 0x04
        case enumerateCredentialsGetNextCredential = 0x05
        case deleteCredential = 0x06
        case updateUserInformation = 0x07
    }

    func clientPIN(_ parameters: CBORMap, waiting: @escaping @Sendable (Bool) -> Void) async throws(CTAPStatus)
        -> CBOR
    {
        guard let number = try CTAPRequest.unsigned(try CTAPRequest.required(parameters[0x02])) else {
            throw .missingParameter
        }
        // The key has no PIN: getPINRetries, setPIN, changePIN, getPinToken and the PIN's token are not its.
        guard let subcommand = PinSubcommand(rawValue: number) else { throw .invalidSubcommand }
        switch subcommand {
        case .getUVRetries:
            return CBOR.map([(0x05, CBOR(records.verificationsLeft))])
        case .getKeyAgreement:
            let kind = try pinProtocol(parameters[0x01])
            guard let key = agreement[kind] else { throw .other }
            return CBOR.map([(0x01, PinUvAuthProtocol.coseKey(key.publicKey))])
        case .getPinUvAuthTokenUsingUvWithPermissions:
            return try await tokenUsingVerification(parameters, waiting: waiting)
        }
    }

    // 6.5.5.7.3. mc and ga need the permissions RP ID, as 6.5.5.7's table says, so the sheet always names the site.
    private func tokenUsingVerification(_ parameters: CBORMap, waiting: @escaping @Sendable (Bool) -> Void)
        async throws(CTAPStatus) -> CBOR
    {
        let kind = try pinProtocol(parameters[0x01])
        let platformKey = try COSE.agreementKey(parameters[0x03])
        guard let requested = try CTAPRequest.unsigned(try CTAPRequest.required(parameters[0x09])) else {
            throw .missingParameter
        }
        let site = try CTAPRequest.text(parameters[0x0A])
        guard requested != 0 else { throw .invalidParameter }
        let permissions = Permissions(rawValue: Int(truncatingIfNeeded: requested & 0x3F))
        guard permissions.isDisjoint(with: [.bioEnrollment, .largeBlobWrite, .configuration]) else {
            throw .unauthorizedPermission
        }
        // The sheet for a site's sign-in or new passkey would not say that it lets the guest manage passkeys too.
        if permissions.contains(.credentialManagement),
            !permissions.isDisjoint(with: [.makeCredential, .getAssertion])
        {
            throw .unauthorizedPermission
        }
        if !permissions.isDisjoint(with: [.makeCredential, .getAssertion]), site == nil { throw .missingParameter }
        if let site, site.isEmpty || site.utf8.count > Self.largestSite { throw .invalidLength }
        guard let agreementKey = agreement[kind], let secret = try? kind.sharedSecret(agreementKey, peer: platformKey)
        else { throw .invalidParameter }
        guard records.verificationsLeft > 0 else { throw .uvBlocked }
        let shown = site.map(SecurityKey.shown)
        let purpose: SecurityKeyQuestion.Purpose =
            if let shown, permissions.contains(.makeCredential) {
                .register(site: shown, account: nil)
            } else if let shown, permissions.contains(.getAssertion) {
                .signIn(site: shown, accounts: [])
            } else {
                .manage
            }
        let (answer, _) = try await verify(purpose, waiting: waiting)
        switch answer {
        case .confirmed: break
        case .timedOut: throw .userActionTimeout
        case .declined: throw .operationDenied
        case .notVerified: throw records.verificationsLeft <= 0 ? .uvBlocked : .uvInvalid
        }
        // The sheet and Touch ID or the password are the person at the Mac: present as well as verified.
        beginUsingToken(userIsPresent: true, permissions: permissions, site: site)
        enumeration = nil
        guard let current = tokens[kind], let encrypted = kind.encrypt(secret, current) else { throw .other }
        return CBOR.map([(0x02, .bytes(encrypted))])
    }

    private func pinProtocol(_ value: CBOR?) throws(CTAPStatus) -> PinUvAuthProtocol {
        guard let number = try CTAPRequest.unsigned(value) else { throw .missingParameter }
        guard let kind = PinUvAuthProtocol(rawValue: Int(clamping: number)) else { throw .invalidParameter }
        return kind
    }

    // MARK: - authenticatorCredentialManagement (6.8)

    func credentialManagement(_ parameters: CBORMap) throws(CTAPStatus) -> CBOR? {
        guard let number = try CTAPRequest.unsigned(try CTAPRequest.required(parameters[0x01])) else {
            throw .missingParameter
        }
        guard let subcommand = ManagementSubcommand(rawValue: number) else { throw .invalidSubcommand }
        let subParameters = try CTAPRequest.map(parameters[0x02])
        // The stateful subcommands follow their first with nothing between (6).
        switch subcommand {
        case .enumerateRPsGetNextRP: return try nextSite()
        case .enumerateCredentialsGetNextCredential: return try nextCredential()
        default: enumeration = nil
        }
        // pinUvAuthParam over the subcommand and its parameters' CBOR, which the decoder kept canonical (6.5.8).
        guard let pinUvAuthParam = try CTAPRequest.bytes(parameters[0x04]) else { throw .puatRequired }
        switch subcommand {
        case .enumerateCredentialsBegin: _ = try CTAPRequest.required(subParameters?[0x01])
        case .deleteCredential: _ = try CTAPRequest.required(subParameters?[0x02])
        case .updateUserInformation:
            _ = try CTAPRequest.required(subParameters?[0x02])
            _ = try CTAPRequest.required(subParameters?[0x03])
        default: break
        }
        let kind = try pinProtocol(parameters[0x03])
        let message = Data([UInt8(number)]) + (subParameters.map { CBOREncoder.encode(.map($0)) } ?? Data())
        guard verifyToken(kind, message, pinUvAuthParam), token.permissions.contains(.credentialManagement) else {
            throw .pinAuthInvalid
        }
        let discoverable = records.credentials.filter(\.discoverable)
        switch subcommand {
        case .getCredsMetadata:
            guard token.site == nil else { throw .pinAuthInvalid }
            return CBOR.map([
                (0x01, CBOR(discoverable.count)),
                (0x02, CBOR(max(0, Self.credentialLimit - records.credentials.count))),
            ])
        case .enumerateRPsBegin:
            guard token.site == nil else { throw .pinAuthInvalid }
            var sites: [String] = []
            for credential in discoverable.sorted(by: { $0.made < $1.made }) where !sites.contains(credential.site) {
                sites.append(credential.site)
            }
            guard let first = sites.first else { throw .noCredentials }
            enumeration = .sites(sites, next: 1, at: time.now(), token: token.serial)
            return siteEntry(first, total: sites.count)
        case .enumerateCredentialsBegin:
            guard let hash = try CTAPRequest.bytes(try CTAPRequest.required(subParameters?[0x01])) else {
                throw .missingParameter
            }
            let found = discoverable.filter { $0.siteHash == hash }.sorted { $0.made < $1.made }
            if let site = token.site, Data(SHA256.hash(data: Data(site.utf8))) != hash { throw .pinAuthInvalid }
            guard let first = found.first else { throw .noCredentials }
            enumeration = .credentials(found, next: 1, at: time.now(), token: token.serial)
            return credentialEntry(first, total: found.count)
        case .deleteCredential:
            let target = try managed(subParameters)
            records.credentials.removeAll { $0.id == target.id }
            try save()
            return nil
        case .updateUserInformation:
            var target = try managed(subParameters)
            let user = try CTAPRequest.user(subParameters?[0x03])
            guard user.id == target.userID else { throw .invalidParameter }
            // An absent or empty name is removed (6.8.6).
            target.userName = user.name.flatMap { $0.isEmpty ? nil : $0 }
            target.displayName = user.displayName.flatMap { $0.isEmpty ? nil : $0 }
            records.credentials = records.credentials.map { $0.id == target.id ? target : $0 }
            try save()
            return nil
        case .enumerateRPsGetNextRP, .enumerateCredentialsGetNextCredential:
            throw .other
        }
    }

    // The credential a descriptor names, which the token's RP ID, if any, owns (6.8.5, 6.8.6).
    private func managed(_ parameters: CBORMap?) throws(CTAPStatus) -> StoredCredential {
        guard let descriptor = try CTAPRequest.map(try CTAPRequest.required(parameters?[0x02])) else {
            throw .missingParameter
        }
        guard let id = try CTAPRequest.bytes(try CTAPRequest.required(descriptor["id"])) else {
            throw .missingParameter
        }
        guard let found = records.credentials.first(where: { $0.discoverable && $0.id == id }) else {
            throw .noCredentials
        }
        if let site = token.site, site != found.site { throw .pinAuthInvalid }
        return found
    }

    private func nextSite() throws(CTAPStatus) -> CBOR {
        guard case .sites(let sites, let next, let at, let serial) = enumeration, next < sites.count,
            fresh(at: at, token: serial)
        else {
            enumeration = nil
            throw .notAllowed
        }
        enumeration = .sites(sites, next: next + 1, at: time.now(), token: serial)
        return siteEntry(sites[next], total: nil)
    }

    private func nextCredential() throws(CTAPStatus) -> CBOR {
        guard case .credentials(let found, let next, let at, let serial) = enumeration, next < found.count,
            fresh(at: at, token: serial)
        else {
            enumeration = nil
            throw .notAllowed
        }
        enumeration = .credentials(found, next: next + 1, at: time.now(), token: serial)
        return credentialEntry(found[next], total: nil)
    }

    // Within the 30 seconds, and while the token that began it is in use (6).
    private func fresh(at: Duration, token serial: Int) -> Bool {
        observeToken()
        return token.inUse && token.serial == serial && time.now() - at <= Self.followLimit
    }

    private func siteEntry(_ site: String, total: Int?) -> CBOR {
        var entry: [(CBOR, CBOR)] = [
            (0x03, CBOR.map([("id", .text(Self.truncated(site)))])),
            (0x04, .bytes(Data(SHA256.hash(data: Data(site.utf8))))),
        ]
        if let total {
            entry.append((0x05, CBOR(total)))
        }
        return CBOR.map(CBORMap(entry))
    }

    private func credentialEntry(_ credential: StoredCredential, total: Int?) -> CBOR {
        var user: [(CBOR, CBOR)] = [("id", .bytes(credential.userID))]
        if let name = credential.userName { user.append(("name", .text(name))) }
        if let name = credential.displayName { user.append(("displayName", .text(name))) }
        var entry: [(CBOR, CBOR)] = [
            (0x06, CBOR.map(CBORMap(user))),
            (0x07, CBOR.map([("id", .bytes(credential.id)), ("type", "public-key")])),
            (0x08, COSE.ec2(credential.publicKey, algorithm: COSE.es256)),
            (0x0A, CBOR(credential.protection)),
        ]
        if let total {
            entry.append((0x09, CBOR(total)))
        }
        return CBOR.map(CBORMap(entry))
    }

    // 6.8.7: at most 32 bytes, the scheme kept where it fits and an ellipsis before the end of the rest.
    static func truncated(_ site: String) -> String {
        let bytes = Array(site.utf8)
        let limit = 32
        guard bytes.count > limit else { return site }
        var stored: [UInt8] = []
        if let colon = bytes.firstIndex(of: UInt8(ascii: ":")) {
            stored += bytes[...colon].prefix(limit)
        }
        if limit - stored.count >= 3 {
            stored += [0xE2, 0x80, 0xA6]
            stored += bytes.suffix(limit - stored.count)
        }
        return String(decoding: stored, as: UTF8.self)
    }
}
