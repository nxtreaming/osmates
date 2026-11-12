import CryptoKit
import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// Cloud clients at the Funnel name (ADR-0194): registration, the Mac's approval, codes, tokens, refresh rotation,
// revocation, audience checks and every refusal, as osmatesd decides them.
@Suite(.timeLimit(.minutes(1))) struct RemoteCloudClientsTests {
    let world = AgentWorld()
    static let site = TailnetName("studio.tail1234.ts.net")!
    static let resource = "https://studio.tail1234.ts.net:8443/mcp"
    static let redirect = "https://claude.ai/api/mcp/auth_callback"
    static let verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
    static let challenge = "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"
    static let passkey = Passkey(
        name: "iPhone", site: site, credential: Data([1]),
        publicKey: P256.Signing.PrivateKey().publicKey.derRepresentation, addedAt: .now)
    let store = FakeRemoteStore(
        settings: RemoteSettings(tailnet: true, cloudClients: true),
        devices: RemoteDeviceBook(passkeys: [RemoteCloudClientsTests.passkey]))
    let launcher = FakeRemoteHelperLauncher()

    func remote(consent: Duration = .seconds(30)) async throws -> RemoteSessions {
        let world = world
        let remote = RemoteSessions(
            store: store, access: world.access, launcher: launcher,
            timing: RemoteSessions.Timing(poll: .milliseconds(5), wakePause: .milliseconds(10), consent: consent),
            now: { world.clock.now })
        try await remote.reportTailnet(.serving(Self.site))
        return remote
    }

    static func facts(_ clientID: String, redirect: String = redirect) -> CloudClientFacts {
        CloudClientFacts(
            clientID: clientID, name: "Claude", redirectHost: OAuthRedirect.host(of: redirect) ?? "",
            documentHost: nil, localhostOnly: false)
    }

    static func request(
        _ clientID: String, profile: AgentProfile = .operator, resource: String = resource
    ) -> CloudConsentRequest {
        CloudConsentRequest(
            client: facts(clientID), redirectURI: redirect, challenge: challenge, resource: resource, scope: "mcp",
            profile: profile, passkey: passkey.id)
    }

    // The page's request waits for the Mac's answer, which the app gives once it lists the consent.
    func consent(
        _ remote: RemoteSessions, _ request: CloudConsentRequest, allow: Bool = true
    ) async throws -> String {
        async let code = remote.requestCloudConsent(request)
        var pending: [CloudConsent] = []
        let deadline = ContinuousClock.now + .seconds(10)
        while pending.isEmpty, ContinuousClock.now < deadline {
            pending = try await remote.cloudConsents(after: nil, waiting: .zero).pending
            try await Task.sleep(for: .milliseconds(5))
        }
        let shown = try #require(pending.first)
        #expect(shown.client == request.client && shown.profile == request.profile && shown.passkey == "iPhone")
        try await remote.answerCloudConsent(shown.id, allow: allow)
        return try await code
    }

    func publicClient(_ remote: RemoteSessions) async throws -> CloudClientRecord {
        try await remote.registerCloudClient(
            CloudRegistration(name: "Claude", redirectURIs: [Self.redirect], authMethod: .none)
        ).client
    }

    func tokens(_ remote: RemoteSessions, client: String, code: String) async throws -> CloudTokens {
        let outcome = try await remote.cloudToken(
            CloudTokenRequest(
                clientID: client, resource: Self.resource,
                grant: .code(code: code, verifier: Self.verifier, redirectURI: Self.redirect)))
        guard case .issued(let tokens) = outcome else {
            Issue.record("refused: \(outcome)")
            throw CancellationError()
        }
        return tokens
    }

    func refused(_ outcome: CloudTokenOutcome) -> OAuthError.Code? {
        if case .refused(let error) = outcome { error.code } else { nil }
    }

    @Test func aRegistrationKeepsOnlyItsSecretsDigestAndIsBounded() async throws {
        let remote = try await remote()
        let registered = try await remote.registerCloudClient(
            CloudRegistration(name: "ChatGPT", redirectURIs: [Self.redirect], authMethod: .secretPost))
        let secret = try #require(registered.secret)
        #expect(CloudSecret.parse(secret, CloudSecret.clientSecret) != nil)
        #expect(CloudClientRecord.isID(registered.client.id))
        #expect(store.cloud?.clients.first?.secret == RemoteTokenDigest(of: secret))
        #expect(!store.storedCloudClients.contains(secret))
        #expect(try await remote.cloudClient(registered.client.id)?.name == "ChatGPT")

        for _ in 1..<CloudListener.registrationsPerMinute {
            _ = try await publicClient(remote)
        }
        await #expect(throws: ServiceError.self) { try await publicClient(remote) }
        world.clock.advance(minutes: 1)
        _ = try await publicClient(remote)
    }

    @Test func nothingIsRegisteredOrAskedWhileCloudClientsAreOffOrTheTailnetPageIsDown() async throws {
        store.saveSettingsQuietly(RemoteSettings(tailnet: true))
        let off = try await remote()
        await #expect(throws: ServiceError.self) { try await publicClient(off) }
        await #expect(throws: ServiceError.self) { try await off.requestCloudConsent(Self.request("x")) }
        #expect(
            refused(
                try await off.cloudToken(
                    CloudTokenRequest(clientID: "x", grant: .refresh(token: "osr_", scope: nil))))
                == .temporarilyUnavailable)

        store.saveSettingsQuietly(RemoteSettings(tailnet: true, cloudClients: true))
        let world = world
        let down = RemoteSessions(store: store, access: world.access, launcher: launcher, now: { world.clock.now })
        await #expect(throws: ServiceError.self) { try await publicClient(down) }
    }

    @Test func theMacsAllowIssuesACodeAndTheCodeTokensBoundToTheResource() async throws {
        let remote = try await remote()
        let client = try await publicClient(remote)
        let code = try await consent(remote, Self.request(client.id, profile: .readOnly))
        #expect(CloudSecret.parse(code, CloudSecret.code) != nil)

        let tokens = try await tokens(remote, client: client.id, code: code)
        #expect(CloudSecret.parse(tokens.accessToken, CloudSecret.access) != nil)
        #expect(CloudSecret.parse(tokens.refreshToken, CloudSecret.refresh) != nil)
        #expect(tokens.expiresIn == 3600 && tokens.scope == "mcp")
        let grant = try #require(try await remote.cloudGrants().first)
        #expect(
            grant.profile == .readOnly && grant.approvedWith == "iPhone" && grant.client.redirectHost == "claude.ai")
        #expect(grant.expiresAt == CloudGrant.seconds(world.clock.now.addingTimeInterval(30 * 24 * 60 * 60)))
        let record = try #require(store.cloud?.grants.first)
        #expect(record.resource == Self.resource && record.refresh == RemoteTokenDigest(of: tokens.refreshToken))
        #expect(!store.storedCloudClients.contains(tokens.accessToken))
        #expect(!store.storedCloudClients.contains(tokens.refreshToken))

        let access = try await remote.checkCloudToken(RemoteTokenDigest(of: tokens.accessToken))
        #expect(access.grant == grant.id)
        #expect(try await remote.remoteStatus().cloudGrants == 1)
    }

    @Test func dontAllowOnTheMacOrNoAnswerIssuesNothing() async throws {
        let remote = try await remote(consent: .milliseconds(400))
        let client = try await publicClient(remote)
        await #expect(throws: ServiceError.deviceNotAllowed("the client wasn't allowed on the Mac")) {
            try await consent(remote, Self.request(client.id), allow: false)
        }
        await #expect(throws: ServiceError.deviceNotAllowed("the client wasn't allowed on the Mac")) {
            try await remote.requestCloudConsent(Self.request(client.id))
        }
        #expect(try await remote.cloudConsents(after: nil, waiting: .zero).pending.isEmpty)
        #expect(try await remote.cloudGrants().isEmpty)
    }

    @Test func aRequestForAnotherResourceOrWithoutAPasskeyIsRefusedBeforeTheMacIsAsked() async throws {
        let remote = try await remote()
        let client = try await publicClient(remote)
        await #expect(throws: ServiceError.self) {
            try await remote.requestCloudConsent(Self.request(client.id, resource: "https://evil.example/mcp"))
        }
        var stranger = Self.request(client.id)
        stranger.passkey = .passkey()
        await #expect(throws: ServiceError.self) { try await remote.requestCloudConsent(stranger) }
        var plain = Self.request(client.id)
        plain.challenge = "plain"
        await #expect(throws: ServiceError.self) { try await remote.requestCloudConsent(plain) }
        #expect(try await remote.cloudConsents(after: nil, waiting: .zero).pending.isEmpty)
    }

    @Test func aCodeWorksOnceForItsClientVerifierRedirectAndResource() async throws {
        let remote = try await remote()
        let client = try await publicClient(remote)
        let other = try await publicClient(remote)

        let code = try await consent(remote, Self.request(client.id))
        func exchange(
            client: String, verifier: String = Self.verifier, redirect: String? = Self.redirect,
            resource: String? = Self.resource
        ) async throws -> CloudTokenOutcome {
            try await remote.cloudToken(
                CloudTokenRequest(
                    clientID: client, resource: resource,
                    grant: .code(code: code, verifier: verifier, redirectURI: redirect)))
        }
        #expect(refused(try await exchange(client: other.id)) == .invalidGrant)

        let second = try await consent(remote, Self.request(client.id))
        let wrongVerifier = try await remote.cloudToken(
            CloudTokenRequest(
                clientID: client.id,
                grant: .code(code: second, verifier: String(repeating: "a", count: 43), redirectURI: Self.redirect)))
        #expect(refused(wrongVerifier) == .invalidGrant)

        let third = try await consent(remote, Self.request(client.id))
        let wrongRedirect = try await remote.cloudToken(
            CloudTokenRequest(
                clientID: client.id,
                grant: .code(code: third, verifier: Self.verifier, redirectURI: "https://claude.ai/other")))
        #expect(refused(wrongRedirect) == .invalidGrant)
        let given = try await consent(remote, Self.request(client.id))
        let noRedirect = try await remote.cloudToken(
            CloudTokenRequest(
                clientID: client.id, grant: .code(code: given, verifier: Self.verifier, redirectURI: nil)))
        #expect(refused(noRedirect) == .invalidGrant)

        let fourth = try await consent(remote, Self.request(client.id))
        let elsewhere = try await remote.cloudToken(
            CloudTokenRequest(
                clientID: client.id, resource: "https://other.tail1234.ts.net:8443/mcp",
                grant: .code(code: fourth, verifier: Self.verifier, redirectURI: Self.redirect)))
        #expect(refused(elsewhere) == .invalidTarget)

        let fifth = try await consent(remote, Self.request(client.id))
        world.clock.advance(minutes: 3)
        #expect(refused(try await tokensOutcome(remote, client.id, fifth)) == .invalidGrant)
        #expect(try await remote.cloudGrants().isEmpty)
    }

    func tokensOutcome(_ remote: RemoteSessions, _ client: String, _ code: String) async throws -> CloudTokenOutcome {
        try await remote.cloudToken(
            CloudTokenRequest(
                clientID: client, grant: .code(code: code, verifier: Self.verifier, redirectURI: Self.redirect)))
    }

    @Test func aCodeRedeemedAgainRevokesWhatItMade() async throws {
        let remote = try await remote()
        let client = try await publicClient(remote)
        let code = try await consent(remote, Self.request(client.id))
        let tokens = try await tokens(remote, client: client.id, code: code)
        #expect(refused(try await tokensOutcome(remote, client.id, code)) == .invalidGrant)
        #expect(try await remote.cloudGrants().isEmpty)
        await #expect(throws: ServiceError.remoteTokenRefused) {
            try await remote.checkCloudToken(RemoteTokenDigest(of: tokens.accessToken))
        }
    }

    @Test func aConfidentialClientSendsItsSecretAndAPublicOneNone() async throws {
        let remote = try await remote()
        let registered = try await remote.registerCloudClient(
            CloudRegistration(name: "ChatGPT", redirectURIs: [Self.redirect], authMethod: .secretBasic))
        let secret = try #require(registered.secret)
        let id = registered.client.id
        let code = try await consent(remote, Self.request(id))
        func exchange(_ secret: String?, method: CloudClientAuthMethod) async throws -> CloudTokenOutcome {
            try await remote.cloudToken(
                CloudTokenRequest(
                    clientID: id, secret: secret, authMethod: method,
                    grant: .code(code: code, verifier: Self.verifier, redirectURI: Self.redirect)))
        }
        #expect(refused(try await exchange(nil, method: .none)) == .invalidClient)
        #expect(
            refused(try await exchange(CloudSecret.make(CloudSecret.clientSecret).text, method: .secretBasic))
                == .invalidClient)
        guard case .issued = try await exchange(secret, method: .secretBasic) else {
            Issue.record("the client's own secret was refused")
            return
        }

        let open = try await publicClient(remote)
        let other = try await consent(remote, Self.request(open.id))
        let withSecret = try await remote.cloudToken(
            CloudTokenRequest(
                clientID: open.id, secret: secret, authMethod: .secretPost,
                grant: .code(code: other, verifier: Self.verifier, redirectURI: Self.redirect)))
        #expect(refused(withSecret) == .invalidClient)
        #expect(
            refused(
                try await remote.cloudToken(
                    CloudTokenRequest(clientID: "nobody", grant: .refresh(token: "osr_", scope: nil))))
                == .invalidClient)
    }

    @Test func eachRefreshRotatesItsTokenAndAReplayRevokesTheGrant() async throws {
        let remote = try await remote()
        let client = try await publicClient(remote)
        let first = try await tokens(
            remote, client: client.id, code: try await consent(remote, Self.request(client.id)))
        func refresh(_ token: String, client: String, scope: String? = nil) async throws -> CloudTokenOutcome {
            try await remote.cloudToken(
                CloudTokenRequest(
                    clientID: client, resource: Self.resource, grant: .refresh(token: token, scope: scope)))
        }
        let other = try await publicClient(remote)
        #expect(refused(try await refresh(first.refreshToken, client: other.id)) == .invalidGrant)
        #expect(refused(try await refresh(first.refreshToken, client: client.id, scope: "admin")) == .invalidScope)

        world.clock.advance(minutes: 61)
        await #expect(throws: ServiceError.remoteTokenRefused) {
            try await remote.checkCloudToken(RemoteTokenDigest(of: first.accessToken))
        }
        guard case .issued(let second) = try await refresh(first.refreshToken, client: client.id, scope: "mcp")
        else {
            Issue.record("the refresh was refused")
            return
        }
        #expect(second.refreshToken != first.refreshToken && second.accessToken != first.accessToken)
        let grant = try await remote.cloudGrants().first?.id
        #expect(try await remote.checkCloudToken(RemoteTokenDigest(of: second.accessToken)).grant == grant)
        #expect(store.cloud?.grants.first?.superseded == [RemoteTokenDigest(of: first.refreshToken)])

        #expect(refused(try await refresh(first.refreshToken, client: client.id)) == .invalidGrant)
        #expect(try await remote.cloudGrants().isEmpty)
        #expect(refused(try await refresh(second.refreshToken, client: client.id)) == .invalidGrant)
        await #expect(throws: ServiceError.remoteTokenRefused) {
            try await remote.checkCloudToken(RemoteTokenDigest(of: second.accessToken))
        }
    }

    @Test func aGrantWhoseClientDoesntComeBackFor30DaysEnds() async throws {
        let remote = try await remote()
        let client = try await publicClient(remote)
        let tokens = try await tokens(
            remote, client: client.id, code: try await consent(remote, Self.request(client.id)))
        world.clock.advance(minutes: 30 * 24 * 60 + 1)
        #expect(try await remote.cloudGrants().isEmpty)
        let outcome = try await remote.cloudToken(
            CloudTokenRequest(clientID: client.id, grant: .refresh(token: tokens.refreshToken, scope: nil)))
        #expect(refused(outcome) == .invalidGrant)
    }

    @Test func aTokenIsForTheNameItWasIssuedAtAlone() async throws {
        let remote = try await remote()
        let client = try await publicClient(remote)
        let tokens = try await tokens(
            remote, client: client.id, code: try await consent(remote, Self.request(client.id)))
        try await remote.reportTailnet(.serving(TailnetName("renamed.tail1234.ts.net")!))
        await #expect(throws: ServiceError.remoteTokenRefused) {
            try await remote.checkCloudToken(RemoteTokenDigest(of: tokens.accessToken))
        }
    }

    @Test func aCloudClientsSessionIsAnAgentSessionOfItsGrantAtTheFunnel() async throws {
        let remote = try await remote()
        let client = try await publicClient(remote)
        let tokens = try await tokens(
            remote, client: client.id, code: try await consent(remote, Self.request(client.id)))
        let grant = try #require(try await remote.cloudGrants().first)
        let hello = RemoteAgentHello(
            credential: .cloud(RemoteTokenDigest(of: tokens.accessToken)), era: .modern, address: "funnel",
            reportedName: "claude-ai")
        let (session, info, _) = try await remote.open(hello)
        let (again, _, _) = try await remote.open(hello)
        #expect(again.id == session.id)
        #expect(session.client.key == "remote:" + grant.id.rawValue && session.client.name == "Claude (claude.ai)")
        #expect(session.client.kind == .remote && session.profile == .operator && session.transport == .http)
        #expect(session.remote == RemoteOrigin(listener: .funnel, address: "funnel", era: .modern))
        #expect(info.credential == .cloud(grant.id) && info.expiresAt == nil)
        #expect(try await remote.remoteConnections().first?.grant == grant.id)

        try await remote.revokeCloudGrant(grant.id)
        #expect(try await remote.remoteConnections().isEmpty)
        await #expect(throws: ServiceError.remoteTokenRefused) { try await remote.open(hello) }
        await #expect(throws: ServiceError.self) { try await remote.revokeCloudGrant(grant.id) }
    }

    @Test func offEndsTheSessionsAndTheAnswersWaitingAndOnNeedsTheTailnetPage() async throws {
        let remote = try await remote()
        let client = try await publicClient(remote)
        let tokens = try await tokens(
            remote, client: client.id, code: try await consent(remote, Self.request(client.id)))
        _ = try await remote.open(
            RemoteAgentHello(
                credential: .cloud(RemoteTokenDigest(of: tokens.accessToken)), era: .modern, address: "funnel"))
        let waiting = Task { try await remote.requestCloudConsent(Self.request(client.id)) }
        try await eventually { try await !remote.cloudConsents(after: nil, waiting: .zero).pending.isEmpty }

        let status = try await remote.changeRemoteSettings(RemoteSettingsChange(tailnet: false))
        #expect(!status.settings.cloudClients && status.cloud == .off)
        await #expect(throws: ServiceError.self) { try await waiting.value }
        #expect(try await remote.remoteConnections().isEmpty)
        await #expect(throws: ServiceError.self) {
            try await remote.checkCloudToken(RemoteTokenDigest(of: tokens.accessToken))
        }
        await #expect(throws: ServiceError.self) {
            try await remote.changeRemoteSettings(RemoteSettingsChange(cloudClients: true))
        }
        #expect(try await remote.remoteStatus().settings.cloudClients == false)
        let back = try await remote.changeRemoteSettings(RemoteSettingsChange(tailnet: true, cloudClients: true))
        #expect(back.settings.cloudClients)
        #expect(try await remote.cloudGrants().count == 1)
    }

    @Test func theFunnelOSMatesAddedKeepsTheHelperUntilItIsRemoved() async throws {
        let remote = try await remote()
        try await remote.recordFunnel(FunnelRecord(name: Self.site))
        _ = try await remote.changeRemoteSettings(RemoteSettingsChange(tailnet: false))
        let state = try await remote.helperState(after: nil, waiting: .zero)
        #expect(!state.settings.servesAnything && state.needsHelper)
        #expect(state.cloud.funnel == FunnelRecord(name: Self.site) && state.cloud.grants.isEmpty)
        try await remote.recordFunnel(nil)
        #expect(try await !remote.helperState(after: nil, waiting: .zero).needsHelper)
    }

    @Test func theStateNamesTheGrantsWhoseTokensTheHelperMayKeep() async throws {
        let remote = try await remote()
        let client = try await publicClient(remote)
        _ = try await tokens(remote, client: client.id, code: try await consent(remote, Self.request(client.id)))
        let grant = try #require(try await remote.cloudGrants().first)
        #expect(try await remote.helperState(after: nil, waiting: .zero).cloud.grants == [grant.id])
        try await remote.revokeCloudGrant(grant.id)
        #expect(try await remote.helperState(after: nil, waiting: .zero).cloud.grants.isEmpty)
    }

    func eventually(_ condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !(try await condition()), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await condition())
    }
}
