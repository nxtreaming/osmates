import Foundation
import OSMatesDomain

// A consent the Mac is asked for, and who waits for its answer.
struct PendingConsent {
    let consent: CloudConsent
    let request: CloudConsentRequest
    let passkey: String
    var waiter: CheckedContinuation<Bool, Never>?
}

// The authorization server's decisions for cloud clients at the Funnel name. osmates-remoted serves its endpoints and
// parses what clients send; osmatesd keeps the registrations, the grants and the digests of every code and token, and
// decides each request, as it decides tokens (ADR-0194).
extension RemoteSessions: CloudClientService, CloudClientHelperService {
    func cloudClients() throws -> CloudClientBook {
        if let cloudBook { return cloudBook }
        do {
            let loaded = try store.loadCloudClients()
            cloudBook = loaded
            return loaded
        } catch {
            throw ServiceError.storageFailed("Cloud clients cannot be read: \(error)")
        }
    }

    func changeCloudClients(_ body: (inout CloudClientBook) throws -> Void) throws {
        var changed = try cloudClients()
        try body(&changed)
        guard changed != cloudBook else { return }
        do {
            try store.saveCloudClients(changed)
        } catch {
            throw ServiceError.storageFailed("Cloud clients cannot be saved: \(error)")
        }
        cloudBook = changed
    }

    // Codes waiting to be redeemed go, and every answer the Mac was asked for is a refusal.
    func cloudClientsWentOff() {
        cloud = .off
        codes = []
        redeemed = []
        for id in Array(consents.keys) {
            settleConsent(id, allowed: false)
        }
    }

    // MARK: - The person's

    public func cloudGrants() async throws -> [CloudGrant] {
        await sweepGrants()
        return try cloudClients().grants.map(\.grant)
    }

    public func revokeCloudGrant(_ id: CloudGrantID) async throws {
        guard try cloudClients().grants.contains(where: { $0.grant.id == id }) else {
            throw ServiceError.invalidInput("There is no cloud client \(id).")
        }
        try changeCloudClients { $0.grants.removeAll { $0.grant.id == id } }
        redeemed.removeAll { $0.grant == id }
        changed()
        await endSessions(ofGrant: id)
    }

    public func cloudConsents(after sequence: UInt64?, waiting wait: Duration) async throws -> CloudConsents {
        let deadline = ContinuousClock.now + wait
        while let after = sequence, consentSequence == after, ContinuousClock.now < deadline {
            try await Task.sleep(for: timing.poll)
        }
        // One whose wait ended is settled and gone already.
        return CloudConsents(
            sequence: consentSequence,
            pending: consents.values.map(\.consent).sorted { $0.requestedAt < $1.requestedAt })
    }

    public func answerCloudConsent(_ id: CloudConsentID, allow: Bool) async throws {
        guard consents[id] != nil else {
            throw ServiceError.invalidInput("This cloud client's request was answered or has expired.")
        }
        settleConsent(id, allowed: allow)
    }

    // MARK: - The helper's

    public func reportCloud(_ state: CloudState) async throws {
        guard try currentSettings().cloudClients else { return }
        cloud = state
    }

    public func recordFunnel(_ record: FunnelRecord?) async throws {
        try changeCloudClients { $0.funnel = record }
        changed()
    }

    // At most `registrationsPerMinute` a minute, and a bounded book of them, so that anyone on the internet who finds
    // the name fills nothing (ADR-0194).
    public func registerCloudClient(_ registration: CloudRegistration) async throws -> CloudRegistered {
        _ = try servingName()
        let at = now()
        registrations.removeAll { at.timeIntervalSince($0) >= 60 }
        guard registrations.count < CloudListener.registrationsPerMinute else {
            throw ServiceError.remoteUnavailable("too many clients registered in the last minute: try again later")
        }
        registrations.append(at)
        let secret = registration.authMethod == .none ? nil : CloudSecret.make(CloudSecret.clientSecret)
        let client = CloudClientRecord(
            name: GuestText.printable(registration.name), redirectURIs: registration.redirectURIs,
            authMethod: registration.authMethod, secret: secret?.digest, registeredAt: at)
        var admitted = false
        try changeCloudClients { admitted = $0.admit(client, at: at) }
        guard admitted else {
            throw ServiceError.remoteUnavailable("this Mac keeps no more cloud clients: revoke one first")
        }
        return CloudRegistered(client: client, secret: secret?.text)
    }

    public func cloudClient(_ id: String) async throws -> CloudClientRecord? {
        _ = try servingName()
        return try cloudClients().client(id)
    }

    // The person signed in with a passkey on the tailnet page; now the Mac names the client, where its codes go and the
    // profile it gets, and only an Allow there issues a code.
    public func requestCloudConsent(_ request: CloudConsentRequest) async throws -> String {
        let name = try servingName()
        guard OAuthResource.matches(request.resource, CloudListener.resource(name)) else {
            throw ServiceError.invalidInput("The request is for another server.")
        }
        guard PKCE.isChallenge(request.challenge), OAuthRedirect.isAcceptable(request.redirectURI) else {
            throw ServiceError.invalidInput("The request's code challenge or redirect URI isn't one this Mac takes.")
        }
        let passkey = try self.passkey(request.passkey)
        guard try cloudClients().grants.count < CloudListener.maximumGrants else {
            throw ServiceError.remoteUnavailable("this Mac keeps no more cloud clients: revoke one first")
        }
        let at = now()
        let wait = timing.consent
        let consent = CloudConsent(
            client: request.client, profile: request.profile, passkey: passkey.name, requestedAt: at,
            expiresAt: at.addingTimeInterval(wait / .seconds(1)))
        let id = consent.id
        let timeout = Task { [weak self] in
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled else { return }
            await self?.settleConsent(id, allowed: false)
        }
        defer { timeout.cancel() }
        let allowed = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            consents[id] = PendingConsent(
                consent: consent, request: request, passkey: passkey.name, waiter: continuation)
            consentSequence += 1
            Task { await presentConsent() }
        }
        guard allowed, (try? servingName()) == name else {
            throw ServiceError.deviceNotAllowed("the client wasn't allowed on the Mac")
        }
        let code = CloudSecret.make(CloudSecret.code)
        codes.removeAll { $0.expiresAt <= now() }
        codes.append(
            CloudCode(
                digest: code.digest, request: request, approvedWith: passkey.name,
                expiresAt: now().addingTimeInterval(CloudListener.codeLifetime)))
        return code.text
    }

    func settleConsent(_ id: CloudConsentID, allowed: Bool) {
        guard let pending = consents.removeValue(forKey: id) else { return }
        consentSequence += 1
        pending.waiter?.resume(returning: allowed)
    }

    public func cloudToken(_ request: CloudTokenRequest) async throws -> CloudTokenOutcome {
        let name: TailnetName
        do {
            name = try servingName()
        } catch {
            return .refused(OAuthError(.temporarilyUnavailable, "Cloud clients are off on this Mac."))
        }
        do {
            return .issued(try await decide(request, resource: CloudListener.resource(name)))
        } catch {
            await endReplayedGrants()
            return .refused(error)
        }
    }

    private func decide(_ request: CloudTokenRequest, resource ours: String) async throws(OAuthError) -> CloudTokens {
        try authenticate(request)
        if let resource = request.resource, !OAuthResource.matches(resource, ours) {
            throw OAuthError(.invalidTarget, "This server issues tokens for \(ours) only.")
        }
        switch request.grant {
        case .code(let code, let verifier, let redirectURI):
            return try redeem(code, verifier: verifier, redirectURI: redirectURI, request, resource: ours)
        case .refresh(let token, let scope):
            return try await refresh(token, scope: scope, request, resource: ours)
        }
    }

    public func checkCloudToken(_ token: RemoteTokenDigest) async throws -> CloudAccess {
        let (record, access) = try cloudRecord(holding: token)
        return CloudAccess(grant: record.grant.id, expiresAt: access.expiresAt)
    }

    // MARK: - Decisions

    // Cloud Clients on, and the tailnet page serving the name the clients reach.
    func servingName() throws -> TailnetName {
        guard try currentSettings().cloudClients else {
            throw ServiceError.remoteUnavailable("Cloud Clients are off on this Mac")
        }
        guard let name = tailnet.name else {
            throw ServiceError.remoteUnavailable("the tailnet page isn't serving, so no client can sign in")
        }
        return name
    }

    func cloudRecord(holding token: RemoteTokenDigest) throws -> (CloudGrantRecord, CloudAccessToken) {
        let name = try servingName()
        guard let (record, access) = try cloudClients().grant(holding: token, at: now()),
            OAuthResource.matches(record.resource, CloudListener.resource(name))
        else { throw ServiceError.remoteTokenRefused }
        return (record, access)
    }

    // An access token's grant, for a session it opens.
    func cloudGrant(holding token: RemoteTokenDigest) throws -> CloudGrant {
        try cloudRecord(holding: token).0.grant
    }

    // A grant a session goes on with, while Cloud Clients serve and nobody revoked it.
    func currentGrant(_ id: CloudGrantID) throws -> CloudGrant {
        _ = try servingName()
        guard let record = try cloudClients().grants.first(where: { $0.grant.id == id }),
            record.grant.expiresAt > now()
        else { throw ServiceError.remoteTokenRefused }
        return record.grant
    }

    func grantUsed(_ id: CloudGrantID) {
        let at = CloudGrant.seconds(now())
        try? changeCloudClients { book in
            if let index = book.grants.firstIndex(where: { $0.grant.id == id }) {
                book.grants[index].grant.lastUsedAt = at
            }
        }
    }

    // A registered client presents the secret it was given, the way it registered or the other one; a client named by
    // its metadata document is public and presents none.
    private func authenticate(_ request: CloudTokenRequest) throws(OAuthError) {
        if CloudClientRecord.isID(request.clientID) {
            guard let client = try? cloudClients().client(request.clientID) else {
                throw OAuthError(.invalidClient, "This server doesn't know the client.")
            }
            switch (client.secret, request.secret) {
            case (nil, nil):
                return
            case (let digest?, let secret?):
                guard CloudSecret.parse(secret, CloudSecret.clientSecret) != nil,
                    RemoteTokenDigest(of: secret).matches(digest)
                else { throw OAuthError(.invalidClient, "The client's secret is wrong.") }
            case (nil, _?):
                throw OAuthError(.invalidClient, "The client registered without a secret.")
            case (_?, nil):
                throw OAuthError(.invalidClient, "The client registered with a secret and sent none.")
            }
        } else if ClientMetadataDocument.isDocumentURL(request.clientID) {
            guard request.secret == nil else {
                throw OAuthError(.invalidClient, "A client named by its metadata document has no secret.")
            }
        } else {
            throw OAuthError(.invalidClient, "This server doesn't know the client.")
        }
    }

    // A code works once, for its client, with its redirect URI and its verifier (RFC 6749 section 4.1.3, RFC 7636
    // section 4.6). One redeemed again revokes what it made (RFC 6749 section 4.1.2).
    private func redeem(
        _ text: String, verifier: String, redirectURI: String?, _ request: CloudTokenRequest, resource: String
    ) throws(OAuthError) -> CloudTokens {
        let at = now()
        codes.removeAll { $0.expiresAt <= at }
        redeemed.removeAll { $0.until <= at }
        guard CloudSecret.parse(text, CloudSecret.code) != nil else {
            throw OAuthError(.invalidGrant, "The code isn't one this server issued.")
        }
        let digest = RemoteTokenDigest(of: text)
        if let again = redeemed.first(where: { $0.digest.matches(digest) }) {
            redeemed.removeAll { $0.grant == again.grant }
            try? changeCloudClients { $0.grants.removeAll { $0.grant.id == again.grant } }
            changed()
            let grant = again.grant
            Task { await self.endSessions(ofGrant: grant) }
            throw OAuthError(.invalidGrant, "The code was used already; what it made is revoked.")
        }
        guard let index = codes.firstIndex(where: { $0.digest.matches(digest) }) else {
            throw OAuthError(.invalidGrant, "The code is unknown or has expired.")
        }
        let code = codes.remove(at: index)
        guard code.request.client.clientID == request.clientID else {
            throw OAuthError(.invalidGrant, "The code was issued to another client.")
        }
        guard redirectURI.map({ $0 == code.request.redirectURI }) ?? !code.request.redirectGiven else {
            throw OAuthError(.invalidGrant, "The redirect_uri differs from the authorization request's.")
        }
        guard PKCE.verifies(verifier, code.request.challenge) else {
            throw OAuthError(.invalidGrant, "The code_verifier doesn't match the code_challenge.")
        }
        guard OAuthResource.matches(code.request.resource, resource) else {
            throw OAuthError(.invalidTarget, "The code is for another resource.")
        }
        let grant = CloudGrant(
            client: code.request.client, profile: code.request.profile, approvedWith: code.approvedWith,
            createdAt: at, lastUsedAt: at, expiresAt: at.addingTimeInterval(CloudListener.refreshLifetime))
        let (access, refresh) = (CloudSecret.make(CloudSecret.access), CloudSecret.make(CloudSecret.refresh))
        let record = CloudGrantRecord(
            grant: grant, resource: resource, scope: code.request.scope, refresh: refresh.digest,
            access: [
                CloudAccessToken(digest: access.digest, expiresAt: at.addingTimeInterval(CloudListener.accessLifetime))
            ])
        do {
            try changeCloudClients { $0.grants.append(record) }
        } catch {
            throw OAuthError(.serverError, "This Mac couldn't keep the grant.")
        }
        redeemed.append((digest, grant.id, code.expiresAt))
        changed()
        return tokens(access: access, refresh: refresh, scope: code.request.scope)
    }

    // Each use rotates the refresh token; one superseded and sent again revokes its grant, since a client and an
    // attacker both hold it (OAuth 2.1 section 4.3.1).
    private func refresh(_ text: String, scope: String?, _ request: CloudTokenRequest, resource: String)
        async throws(OAuthError) -> CloudTokens
    {
        await sweepGrants()
        guard CloudSecret.parse(text, CloudSecret.refresh) != nil else {
            throw OAuthError(.invalidGrant, "The refresh token isn't one this server issued.")
        }
        let digest = RemoteTokenDigest(of: text)
        let book = (try? cloudClients()) ?? CloudClientBook()
        if let replayed = book.grants.first(where: { $0.superseded.contains { $0.matches(digest) } }) {
            replays.insert(replayed.grant.id)
            throw OAuthError(.invalidGrant, "The refresh token was used already; the grant is revoked.")
        }
        guard let index = book.grants.firstIndex(where: { $0.refresh.matches(digest) }) else {
            throw OAuthError(.invalidGrant, "The refresh token is unknown, expired or revoked.")
        }
        var record = book.grants[index]
        guard record.grant.client.clientID == request.clientID else {
            throw OAuthError(.invalidGrant, "The refresh token was issued to another client.")
        }
        guard OAuthResource.matches(record.resource, resource) else {
            throw OAuthError(.invalidTarget, "The refresh token is for another resource.")
        }
        if let scope {
            let asked = Set(scope.split(separator: " ").map(String.init))
            guard asked.isSubset(of: [CloudListener.scope, CloudListener.offlineScope]) else {
                throw OAuthError(.invalidScope, "This server grants the mcp scope only.")
            }
        }
        let at = now()
        let (access, refresh) = (CloudSecret.make(CloudSecret.access), CloudSecret.make(CloudSecret.refresh))
        record.superseded = Array((record.superseded + [record.refresh]).suffix(CloudListener.supersededKept))
        record.refresh = refresh.digest
        let issued = CloudAccessToken(
            digest: access.digest, expiresAt: at.addingTimeInterval(CloudListener.accessLifetime))
        let live = record.access.filter { $0.expiresAt > at }
        record.access = Array((live + [issued]).suffix(CloudListener.accessTokensKept))
        record.grant.lastUsedAt = CloudGrant.seconds(at)
        record.grant.expiresAt = CloudGrant.seconds(at.addingTimeInterval(CloudListener.refreshLifetime))
        do {
            try changeCloudClients { book in
                if let index = book.grants.firstIndex(where: { $0.grant.id == record.grant.id }) {
                    book.grants[index] = record
                }
            }
        } catch {
            throw OAuthError(.serverError, "This Mac couldn't keep the grant.")
        }
        return tokens(access: access, refresh: refresh, scope: record.scope)
    }

    private func tokens(access: RemoteTokenSecret, refresh: RemoteTokenSecret, scope: String) -> CloudTokens {
        CloudTokens(
            accessToken: access.text, refreshToken: refresh.text, expiresIn: Int(CloudListener.accessLifetime),
            scope: scope)
    }

    // A replayed refresh token's grant ends, with its sessions.
    private func endReplayedGrants() async {
        let ended = replays
        replays = []
        guard !ended.isEmpty else { return }
        try? changeCloudClients { $0.grants.removeAll { ended.contains($0.grant.id) } }
        changed()
        for grant in ended {
            await endSessions(ofGrant: grant)
        }
    }

    // Grants whose client didn't come back within the refresh token's lifetime end.
    func sweepGrants() async {
        var ended: [CloudGrantID] = []
        try? changeCloudClients { ended = $0.sweep(at: now()) }
        guard !ended.isEmpty else { return }
        changed()
        for grant in ended {
            await endSessions(ofGrant: grant)
        }
    }
}
