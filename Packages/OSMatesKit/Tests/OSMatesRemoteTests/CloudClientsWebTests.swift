import CryptoKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesMCP
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesRemote

// Cloud clients at the Funnel name (ADR-0194): the Funnel's endpoint, the authorization page, the funnel OSMates adds
// and removes, and Tailscale's serve config, against fakes of osmatesd and Tailscale.
@Suite(.timeLimit(.minutes(1))) struct CloudClientsWebTests {
    static let site = TailnetName("studio.tail1234.ts.net")!
    static let host = "studio.tail1234.ts.net:8443"
    static let challenge = "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"
    static let redirect = "https://claude.ai/api/mcp/auth_callback"

    static func head(
        _ method: String, _ path: String, host: String = CloudClientsWebTests.host, fields more: [HTTPField] = []
    ) -> HTTPHead {
        HTTPHead(method: method, target: path, fields: [HTTPField("Host", host)] + more)
    }

    static func form(_ path: String, _ body: String, more: [HTTPField] = []) -> (HTTPHead, Data) {
        let fields = [
            HTTPField("Content-Type", "application/x-www-form-urlencoded"),
            HTTPField("Content-Length", String(body.utf8.count)),
        ]
        return (head("POST", path, fields: fields + more), Data(body.utf8))
    }

    static func json(_ path: String, _ body: String) -> (HTTPHead, Data) {
        let fields = [
            HTTPField("Content-Type", "application/json"), HTTPField("Content-Length", String(body.utf8.count)),
        ]
        return (head("POST", path, fields: fields), Data(body.utf8))
    }

    static func answer(_ reply: HTTPReply) throws -> HTTPAnswer {
        guard case .answer(let answer) = reply else { throw CancellationError() }
        return answer
    }

    static func object(_ answer: HTTPAnswer) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: answer.body)) as? [String: Any] ?? [:]
    }

    func endpoint(
        _ clients: FakeCloudClients, opener: FakeRemoteSessionOpener = FakeRemoteSessionOpener(),
        clock: @escaping @Sendable () -> ContinuousClock.Instant = { .now }
    ) -> (CloudEndpoint, MCPEndpoint) {
        let mcp = MCPEndpoint(
            rules: .cloud(Self.site), opener: opener,
            makeServer: MCPEndpoint.sessionServer(version: "1.0.0", recognizer: FakeTextRecognizer()))
        return (CloudEndpoint(site: Self.site, macName: "Studio", mcp: mcp, service: clients, clock: clock), mcp)
    }

    // MARK: - The Funnel's endpoint

    @Test func theNameTheOriginTheMethodTheLengthAndTheTypeAreCheckedBeforeTheBody() {
        let (endpoint, _) = endpoint(FakeCloudClients())
        #expect(endpoint.screen(Self.head("GET", CloudListener.serverMetadataPath)) == nil)
        #expect(endpoint.screen(Self.head("GET", "/", host: "studio.tail1234.ts.net"))?.status == 421)
        #expect(endpoint.screen(Self.head("GET", "/", host: "evil.example:8443"))?.status == 421)
        #expect(
            endpoint.screen(
                Self.head(
                    "GET", CloudListener.serverMetadataPath, fields: [HTTPField("Origin", "https://evil.example")]))?
                .status == 403)
        #expect(endpoint.screen(Self.head("POST", CloudListener.serverMetadataPath))?.status == 405)
        #expect(endpoint.screen(Self.head("GET", "/elsewhere"))?.status == 404)
        #expect(endpoint.screen(Self.head("GET", CloudListener.tokenPath))?.status == 405)
        #expect(endpoint.screen(Self.head("POST", CloudListener.tokenPath))?.status == 411)
        let large = Self.head(
            "POST", CloudListener.tokenPath,
            fields: [
                HTTPField("Content-Length", "20000"), HTTPField("Content-Type", "application/x-www-form-urlencoded"),
            ])
        #expect(endpoint.screen(large)?.status == 413)
        #expect(endpoint.screen(Self.json(CloudListener.tokenPath, "{}").0)?.status == 415)
        #expect(endpoint.screen(Self.form(CloudListener.registrationPath, "a=b").0)?.status == 415)
        #expect(endpoint.screen(Self.form(CloudListener.tokenPath, "a=b").0) == nil)
    }

    @Test func theDiscoveryDocumentsAreAtTheirWellKnownPaths() async throws {
        let (endpoint, _) = endpoint(FakeCloudClients())
        for path in [CloudListener.resourceMetadataPath, CloudListener.rootResourceMetadataPath] {
            let answer = try Self.answer(
                await endpoint.respond(to: Self.head("GET", path), body: Data(), peer: "funnel"))
            #expect(answer.status == 200)
            #expect(Self.object(answer)["resource"] as? String == "https://studio.tail1234.ts.net:8443/mcp")
        }
        let server = try Self.answer(
            await endpoint.respond(to: Self.head("GET", CloudListener.serverMetadataPath), body: Data(), peer: "funnel")
        )
        #expect(Self.object(server)["issuer"] as? String == "https://studio.tail1234.ts.net:8443")
    }

    @Test func aRegistrationIs201WithItsClientAndARefusalIsRFC7591s() async throws {
        let clients = FakeCloudClients()
        let (endpoint, _) = endpoint(clients)
        let (head, body) = Self.json(
            CloudListener.registrationPath,
            #"{"redirect_uris":["https://claude.ai/api/mcp/auth_callback"],"client_name":"Claude","token_endpoint_auth_method":"none"}"#
        )
        let made = try Self.answer(await endpoint.respond(to: head, body: body, peer: "funnel"))
        #expect(made.status == 201 && made.fields.contains(HTTPField("Cache-Control", "no-store")))
        let object = Self.object(made)
        #expect(CloudClientRecord.isID(object["client_id"] as? String ?? "") && object["client_secret"] == nil)
        #expect(clients.calls.registrations.first?.name == "Claude")

        let (badHead, badBody) = Self.json(
            CloudListener.registrationPath, #"{"redirect_uris":["http://claude.ai/cb"]}"#)
        let refused = try Self.answer(await endpoint.respond(to: badHead, body: badBody, peer: "funnel"))
        #expect(refused.status == 400 && Self.object(refused)["error"] as? String == "invalid_redirect_uri")
    }

    @Test func theTokenEndpointAnswersRFC6749sFormsWithoutCaching() async throws {
        let clients = FakeCloudClients()
        let (endpoint, _) = endpoint(clients)
        let verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
        let (head, body) = Self.form(
            CloudListener.tokenPath, "grant_type=authorization_code&code=osc_x&code_verifier=\(verifier)&client_id=c")
        clients.answerTokens(
            with: .issued(CloudTokens(accessToken: "osa_a", refreshToken: "osr_r", expiresIn: 3600, scope: "mcp")))
        let issued = try Self.answer(await endpoint.respond(to: head, body: body, peer: "funnel"))
        #expect(issued.status == 200 && issued.fields.contains(HTTPField("Cache-Control", "no-store")))
        let tokens = Self.object(issued)
        #expect(tokens["access_token"] as? String == "osa_a" && tokens["token_type"] as? String == "Bearer")
        #expect(tokens["expires_in"] as? Int == 3600 && tokens["refresh_token"] as? String == "osr_r")
        #expect(clients.calls.tokens.first?.clientID == "c")

        clients.answerTokens(with: .refused(OAuthError(.invalidGrant, "no")))
        let refused = try Self.answer(await endpoint.respond(to: head, body: body, peer: "funnel"))
        #expect(refused.status == 400 && Self.object(refused)["error"] as? String == "invalid_grant")

        let basic = "Basic " + Data("c:oss_x".utf8).base64EncodedString()
        let (basicHead, basicBody) = Self.form(
            CloudListener.tokenPath, "grant_type=refresh_token&refresh_token=osr_r",
            more: [HTTPField("Authorization", basic)])
        clients.answerTokens(with: .refused(OAuthError(.invalidClient, "no")))
        let client = try Self.answer(await endpoint.respond(to: basicHead, body: basicBody, peer: "funnel"))
        #expect(
            client.status == 401 && client.fields.contains(HTTPField("WWW-Authenticate", #"Basic realm="OSMates""#)))

        let (bad, badBody) = Self.form(CloudListener.tokenPath, "grant_type=password&client_id=c")
        let unsupported = try Self.answer(await endpoint.respond(to: bad, body: badBody, peer: "funnel"))
        #expect(Self.object(unsupported)["error"] as? String == "unsupported_grant_type")
    }

    @Test func requestsWithoutALiveTokenAreLimitedTo10ASecond() async throws {
        let start = ContinuousClock.now
        let instant = Mutex(start)
        let (endpoint, _) = endpoint(FakeCloudClients(), clock: { instant.withLock { $0 } })
        let head = Self.head("GET", CloudListener.serverMetadataPath)
        for _ in 0..<CloudListener.unauthenticatedPerSecond {
            #expect(try Self.answer(await endpoint.respond(to: head, body: Data(), peer: "funnel")).status == 200)
        }
        #expect(try Self.answer(await endpoint.respond(to: head, body: Data(), peer: "funnel")).status == 429)
        instant.withLock { $0 = start + .seconds(1) }
        #expect(try Self.answer(await endpoint.respond(to: head, body: Data(), peer: "funnel")).status == 200)
    }

    // The listener the Funnel forwards to, over loopback, as tailscaled's raw TCP reaches it.
    @Test func theListenerServesTheEndpointOnLoopback() async throws {
        let (endpoint, _) = endpoint(FakeCloudClients())
        let listener = try await CloudWebListener(port: 0, security: .plain, endpoint: endpoint)
        defer { Task { await listener.close() } }
        let connection = try await LoopbackPeer.connected(to: listener.port)
        try await connection.send(
            "GET /.well-known/oauth-authorization-server HTTP/1.1\r\nHost: \(Self.host)\r\nConnection: close\r\n\r\n")
        let (answer, closed) = await connection.readUntilClosed()
        #expect(answer.hasPrefix("HTTP/1.1 200") && closed)
        #expect(answer.contains(#""issuer":"https://studio.tail1234.ts.net:8443""#))
        let other = try await LoopbackPeer.connected(to: listener.port)
        try await other.send("GET / HTTP/1.1\r\nHost: 127.0.0.1:7333\r\nConnection: close\r\n\r\n")
        #expect(await other.readUntilClosed().text.hasPrefix("HTTP/1.1 421"))
    }

    // MARK: - MCP at the Funnel name

    static func mcp(_ token: String?) -> (HTTPHead, Data) {
        let body =
            #"{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}}}"#
        var fields = [
            HTTPField("Content-Type", "application/json"), HTTPField("Accept", "application/json, text/event-stream"),
            HTTPField("MCP-Protocol-Version", "2026-07-28"), HTTPField("Mcp-Method", "tools/list"),
        ]
        if let token { fields.append(HTTPField("Authorization", "Bearer \(token)")) }
        return (head("POST", CloudListener.mcpPath, fields: fields), Data(body.utf8))
    }

    @Test func mcpWithoutAnAccessTokenSaysWhereTheAuthorizationServerIs() async throws {
        let opener = FakeRemoteSessionOpener()
        let (endpoint, _) = endpoint(FakeCloudClients(), opener: opener)
        let challenge = OAuthMetadata.challenge(Self.site, refusedToken: false)
        let (none, _) = Self.mcp(nil)
        #expect(endpoint.screen(none)?.status == 401)
        #expect(endpoint.screen(none)?.fields.contains(HTTPField("WWW-Authenticate", challenge)) == true)
        // The person's own `osm_` tokens are for Local alone.
        #expect(endpoint.screen(Self.mcp(opener.secret.text).0)?.status == 401)

        let unknown = Self.mcp(CloudSecret.make(CloudSecret.access).text)
        let refused = try Self.answer(await endpoint.respond(to: unknown.0, body: unknown.1, peer: "funnel"))
        #expect(refused.status == 401)
        #expect(
            refused.fields.contains(
                HTTPField("WWW-Authenticate", OAuthMetadata.challenge(Self.site, refusedToken: true))))
        #expect(opener.opened.isEmpty)
    }

    @Test func aGrantsAccessTokensShareItsSessionAndAreCheckedOnceUntilTheyExpire() async throws {
        let opener = FakeRemoteSessionOpener()
        let (endpoint, mcp) = endpoint(FakeCloudClients(), opener: opener)
        for token in [opener.cloudSecret, opener.cloudSecret, opener.nextCloudSecret] {
            let (head, body) = Self.mcp(token.text)
            guard case .stream = await endpoint.respond(to: head, body: body, peer: "funnel") else {
                Issue.record("the request was refused")
                return
            }
        }
        #expect(opener.opened.count == 1 && opener.cloudChecks == 2)
        #expect(opener.opened.first?.session.credential == .cloud(opener.grant))
        #expect(opener.opened.first?.hello.address == "funnel")

        // osmatesd's next state no longer has the grant: its tokens are asked about again, and refused once revoked.
        await mcp.keepGrants([])
        opener.revoke(opener.cloudSecret)
        let (head, body) = Self.mcp(opener.cloudSecret.text)
        #expect(try Self.answer(await endpoint.respond(to: head, body: body, peer: "funnel")).status == 401)
        #expect(opener.cloudChecks == 3)
    }

    @Test func anExpiredAccessTokenIsRefusedWithoutAskingAgain() async throws {
        let now = Mutex(Date.now)
        let opener = FakeRemoteSessionOpener(expiresAt: Date.now.addingTimeInterval(60))
        let mcp = MCPEndpoint(
            rules: .cloud(Self.site), opener: opener, now: { now.withLock { $0 } },
            makeServer: MCPEndpoint.sessionServer(version: "1.0.0", recognizer: FakeTextRecognizer()))
        let endpoint = CloudEndpoint(site: Self.site, macName: "Studio", mcp: mcp, service: FakeCloudClients())
        let (head, body) = Self.mcp(opener.cloudSecret.text)
        guard case .stream = await endpoint.respond(to: head, body: body, peer: "funnel") else {
            Issue.record("the request was refused")
            return
        }
        now.withLock { $0 = $0.addingTimeInterval(61) }
        #expect(try Self.answer(await endpoint.respond(to: head, body: body, peer: "funnel")).status == 401)
        #expect(opener.cloudChecks == 1)
    }

    // MARK: - The authorization page

    static let passkey = Passkey(
        name: "iPhone", site: site, credential: Data([1]),
        publicKey: P256.Signing.PrivateKey().publicKey.derRepresentation, addedAt: .now)

    func authorizer(
        _ clients: FakeCloudClients, documents: FakeClientDocuments = FakeClientDocuments(), enabled: Bool = true
    ) -> CloudAuthorizer {
        CloudAuthorizer(site: Self.site, service: clients, documents: documents, enabled: { enabled })
    }

    static func query(_ client: String, redirect: String? = redirect, extra: String = "") -> String {
        var parts = [
            "response_type=code", "client_id=" + OAuthForm.escaped(client), "code_challenge=" + challenge,
            "code_challenge_method=S256", "state=st", "resource=" + OAuthForm.escaped(CloudListener.resource(site)),
        ]
        if let redirect {
            parts.append("redirect_uri=" + OAuthForm.escaped(redirect))
        }
        return parts.joined(separator: "&") + extra
    }

    func registered(_ clients: FakeCloudClients) -> CloudClientRecord {
        let client = CloudClientRecord(
            name: "Claude", redirectURIs: [Self.redirect], authMethod: .none, secret: nil, registeredAt: .now)
        clients.know(client)
        return client
    }

    @Test func aClientOrRedirectProblemIsShownAndNeverRedirected() async {
        let clients = FakeCloudClients()
        let authorizer = authorizer(clients)
        let client = registered(clients)
        for query in [
            "", "client_id=osmc-00000000000000000000000000000000", Self.query("unknown"),
            Self.query(client.id, redirect: "https://evil.example/cb"),
            Self.query("https://claude.ai/oauth/metadata"),
        ] {
            guard case .refused = await authorizer.begin(query: query, as: Self.passkey.id) else {
                Issue.record("\(query) wasn't refused on the page")
                continue
            }
        }
        guard
            case .refused = await self.authorizer(clients, enabled: false).begin(
                query: Self.query(client.id), as: Self.passkey.id)
        else {
            Issue.record("Cloud Clients off took a request")
            return
        }
        #expect(clients.calls.consents.isEmpty)
    }

    @Test func otherProblemsGoBackToTheClientWithTheIssuer() async {
        let clients = FakeCloudClients()
        let authorizer = authorizer(clients)
        let client = registered(clients)
        let step = await authorizer.begin(
            query: Self.query(client.id).replacing("code_challenge_method=S256", with: "code_challenge_method=plain"),
            as: Self.passkey.id)
        guard case .redirect(let url) = step else {
            Issue.record("not redirected: \(step)")
            return
        }
        #expect(url.hasPrefix(Self.redirect + "?error=invalid_request&"))
        #expect(url.contains("&state=st&iss=https%3A%2F%2Fstudio.tail1234.ts.net%3A8443"))
    }

    @Test func theMacsAllowSendsTheCodeAndEitherRefusalSendsAccessDenied() async throws {
        let clients = FakeCloudClients()
        let authorizer = authorizer(clients)
        let client = registered(clients)
        guard case .ask(let ask) = await authorizer.begin(query: Self.query(client.id), as: Self.passkey.id) else {
            Issue.record("not asked")
            return
        }
        #expect(ask.client == "Claude" && ask.redirectHost == "claude.ai" && !ask.localhostOnly)
        guard case .refused = await authorizer.answer(ask.request, allow: true, profile: .full, as: .passkey()) else {
            Issue.record("another passkey answered")
            return
        }

        clients.answerConsents(with: .success("osc_code"))
        guard case .ask(let again) = await authorizer.begin(query: Self.query(client.id), as: Self.passkey.id) else {
            Issue.record("not asked")
            return
        }
        #expect(
            await authorizer.answer(again.request, allow: true, profile: .full, as: Self.passkey.id) == .waiting)
        guard case .refused = await authorizer.poll(again.request, as: .passkey()) else {
            Issue.record("another passkey read the Mac's answer")
            return
        }
        let allowed = try await settled(authorizer, again.request)
        #expect(
            allowed
                == .redirect(
                    Self.redirect + "?code=osc_code&state=st&iss=https%3A%2F%2Fstudio.tail1234.ts.net%3A8443"))
        let request = try #require(clients.calls.consents.last)
        #expect(request.profile == .full && request.challenge == Self.challenge && request.redirectGiven)
        #expect(request.client.clientID == client.id && request.passkey == Self.passkey.id)
        #expect(request.resource == CloudListener.resource(Self.site) && request.scope == "mcp")
        guard case .refused = await authorizer.answer(again.request, allow: true, profile: .full, as: Self.passkey.id)
        else {
            Issue.record("a request answered twice")
            return
        }

        clients.answerConsents(with: .failure(.deviceNotAllowed("no")))
        for allow in [true, false] {
            guard case .ask(let next) = await authorizer.begin(query: Self.query(client.id), as: Self.passkey.id)
            else {
                Issue.record("not asked")
                return
            }
            var step = await authorizer.answer(next.request, allow: allow, profile: .operator, as: Self.passkey.id)
            if step == .waiting {
                step = try await settled(authorizer, next.request)
            }
            guard case .redirect(let url) = step else {
                Issue.record("not redirected")
                return
            }
            #expect(url.hasPrefix(Self.redirect + "?error=access_denied&"))
        }
        #expect(clients.calls.consents.count == 2)
    }

    // The page's polls until the Mac answers.
    func settled(_ authorizer: CloudAuthorizer, _ id: String) async throws -> CloudAuthorizer.Step {
        var step = await authorizer.poll(id, as: Self.passkey.id)
        let deadline = ContinuousClock.now + .seconds(10)
        while step == .waiting, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
            step = await authorizer.poll(id, as: Self.passkey.id)
        }
        return step
    }

    @Test func aMetadataDocumentsClientIsFetchedOnceAndNamesItsHost() async {
        let url = "https://claude.ai/oauth/mcp-oauth-client-metadata"
        let document = Data(
            #"{"client_id":"\#(url)","client_name":"Claude","redirect_uris":["http://localhost:3000/cb"]}"#.utf8)
        let documents = FakeClientDocuments([url: document])
        let authorizer = authorizer(FakeCloudClients(), documents: documents)
        for _ in 0..<2 {
            guard
                case .ask(let ask) = await authorizer.begin(
                    query: Self.query(url, redirect: "http://localhost:3000/cb"), as: Self.passkey.id)
            else {
                Issue.record("not asked")
                return
            }
            #expect(ask.documentHost == "claude.ai" && ask.redirectHost == "localhost:3000" && ask.localhostOnly)
        }
        #expect(documents.fetches == 1)
    }

    @Test func thePageAsksOnlyForASignedInPasskey() async throws {
        let clients = FakeCloudClients()
        let client = registered(clients)
        let sessions = WebSessions()
        await sessions.follow([TailnetPasskey(Self.passkey)])
        let endpoint = WebEndpoint(
            site: Self.site, macName: "Studio", requests: FakePasskeyHelper(), service: FakePasskeyHelper(),
            sessions: sessions, signer: nil, authorizer: authorizer(clients))
        #expect(WebPages.page(CloudListener.authorizePath, site: Self.site)?.status == 200)
        let body = try JSONSerialization.data(withJSONObject: ["query": Self.query(client.id)])
        func post(_ cookie: String?) -> HTTPHead {
            var fields = [
                HTTPField("Host", "studio.tail1234.ts.net:7332"),
                HTTPField("Origin", TailnetListener.origin(Self.site)),
                HTTPField("Content-Type", "application/json"),
            ]
            if let cookie { fields.append(HTTPField("Cookie", "__Host-osm=\(cookie)")) }
            return HTTPHead(method: "POST", target: "/v1/web/oauth/request", fields: fields)
        }
        let stranger = try Self.answer(await endpoint.respond(to: post(nil), body: body, peer: "100.64.0.9:5"))
        #expect(stranger.status == 401)
        let cookie = await sessions.open(Self.passkey.id)
        let asked = try Self.answer(await endpoint.respond(to: post(cookie), body: body, peer: "100.64.0.9:5"))
        let ask = Self.object(asked)["ask"] as? [String: Any]
        #expect(asked.status == 200 && ask?["client"] as? String == "Claude")
    }

    // MARK: - The funnel

    final class Listens: Sendable {
        let count = Mutex(0)
    }

    func service(
        _ funnel: FakeFunnel, _ clients: FakeCloudClients, listens: Listens = Listens()
    ) -> CloudService {
        CloudService(
            funnel: funnel, service: clients, macName: "Studio",
            makeMCP: { name in
                MCPEndpoint(
                    rules: .cloud(name), opener: FakeRemoteSessionOpener(),
                    makeServer: MCPEndpoint.sessionServer(version: "1.0.0", recognizer: FakeTextRecognizer()))
            },
            listen: { _, _ in
                listens.count.withLock { $0 += 1 }
                return FakeRemoteListener()
            }, timing: CloudService.Timing(retry: .milliseconds(20)))
    }

    static func state(on: Bool, funnel: FunnelRecord? = nil) -> RemoteHelperState {
        RemoteHelperState(
            sequence: 1, settings: RemoteSettings(tailnet: true, cloudClients: on),
            cloud: CloudHelperState(funnel: funnel))
    }

    static func found() -> TailnetSelf {
        TailnetSelf(name: site, addresses: [IPAddress("100.1.2.3")!], issuesCertificates: true)
    }

    static let identity = try? TailnetIdentity(pem: TailnetWebTests.pem(), name: site)

    @Test func onAddsTheFunnelAfterTheListenerAndOsmatesdsRecord() async throws {
        let funnel = FakeFunnel()
        let clients = FakeCloudClients()
        let listens = Listens()
        let cloud = service(funnel, clients, listens: listens)
        await cloud.follow(Self.state(on: true))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { clients.calls.reports.last == .starting }
        let identity = try #require(Self.identity)
        await cloud.tailnet(Self.found(), identity)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) {
            clients.calls.reports.last == .serving(Self.site)
        }
        let record = FunnelRecord(name: Self.site)
        #expect(listens.count.withLock { $0 } == 1 && clients.calls.records == [record])
        #expect(funnel.steps == [.add(record)])
        #expect(await cloud.name == Self.site)
        await cloud.follow(Self.state(on: false))
    }

    @Test func aPortThatServesSomethingElseOrNoFunnelAttributeAddsNothing() async throws {
        let funnel = FakeFunnel(port: FunnelPort(servesWeb: true))
        let clients = FakeCloudClients()
        let cloud = service(funnel, clients)
        let identity = try #require(Self.identity)
        await cloud.follow(Self.state(on: true))
        await cloud.tailnet(Self.found(), identity)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) {
            clients.calls.reports.last == .failed(.portInUse("a web server"))
        }
        #expect(funnel.steps.isEmpty && clients.calls.records.isEmpty)
        await cloud.follow(Self.state(on: false))

        let other = FakeFunnel(allowed: false)
        let refused = FakeCloudClients()
        let off = service(other, refused)
        await off.follow(Self.state(on: true))
        await off.tailnet(Self.found(), identity)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) {
            refused.calls.reports.last == .failed(.funnelOff)
        }
        #expect(other.steps.isEmpty)
        // The person allows Funnel in the policy while the tailnet page keeps serving: the next try adds it.
        other.allow(true)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) {
            refused.calls.reports.last == .serving(Self.site)
        }
        #expect(other.steps == [.add(FunnelRecord(name: Self.site))])
        await off.follow(Self.state(on: false))
    }

    @Test func offRemovesTheFunnelOSMatesAddedAndNothingElse() async throws {
        let record = FunnelRecord(name: Self.site)
        let funnel = FakeFunnel(port: FunnelPort(forward: record.forward, funnel: true))
        let clients = FakeCloudClients()
        let cloud = service(funnel, clients)
        await cloud.follow(Self.state(on: false, funnel: record))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { clients.calls.records == [nil] }
        #expect(funnel.steps == [.remove(record)])

        let changed = FakeFunnel(port: FunnelPort(forward: "127.0.0.1:9000", funnel: true))
        let kept = FakeCloudClients()
        await service(changed, kept).follow(Self.state(on: false, funnel: record))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { kept.calls.records == [nil] }
        #expect(changed.steps.isEmpty && changed.port?.forward == "127.0.0.1:9000")

        let failing = FakeFunnel(port: FunnelPort(forward: record.forward, funnel: true))
        failing.fail(.funnel("tailscaled isn't running"))
        let waiting = FakeCloudClients()
        await service(failing, waiting).follow(Self.state(on: false, funnel: record))
        try await Task.sleep(for: .milliseconds(50))
        #expect(waiting.calls.records.isEmpty)
    }

    // osmatesd's state from before the record comes first, then one with it; the removal waits for the add.
    @Test func offWhileTheFunnelIsAddedRemovesItOnceTheAddLands() async throws {
        let record = FunnelRecord(name: Self.site)
        let funnel = FakeFunnel()
        funnel.hold()
        let clients = FakeCloudClients()
        let cloud = service(funnel, clients)
        let identity = try #require(Self.identity)
        await cloud.follow(Self.state(on: true))
        await cloud.tailnet(Self.found(), identity)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { funnel.adding == 1 }
        await cloud.follow(Self.state(on: false))
        await cloud.follow(Self.state(on: false, funnel: record))
        try await Task.sleep(for: .milliseconds(50))
        #expect(funnel.steps.isEmpty && clients.calls.records == [record])
        funnel.release()
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { clients.calls.records == [record, nil] }
        #expect(funnel.steps == [.add(record), .remove(record)] && funnel.port == nil)
        #expect(await cloud.name == nil && clients.calls.reports.last == .off)
    }

    // MARK: - Tailscale's serve config

    @Test func theServeConfigSaysWhatForwardsThePortAndWhetherItIsPublic() throws {
        let ours = Data(
            #"{"TCP":{"8443":{"TCPForward":"127.0.0.1:7333"}},"AllowFunnel":{"studio.tail1234.ts.net:8443":true}}"#.utf8
        )
        let port = try #require(TailscaleCommand.parsePort(ours, port: 8443, name: Self.site))
        #expect(port.funnel && port.isOSMates(FunnelRecord(name: Self.site)))
        #expect(TailscaleCommand.parsePort(ours, port: 443, name: Self.site) == nil)
        #expect(TailscaleCommand.parsePort(Data("null".utf8), port: 8443, name: Self.site) == nil)

        let tailnetOnly = Data(#"{"TCP":{"8443":{"TCPForward":"127.0.0.1:7333"}}}"#.utf8)
        #expect(TailscaleCommand.parsePort(tailnetOnly, port: 8443, name: Self.site)?.funnel == false)
        let terminated = Data(
            #"{"TCP":{"8443":{"TCPForward":"127.0.0.1:7333","TerminateTLS":"studio.tail1234.ts.net"}}}"#.utf8)
        #expect(
            TailscaleCommand.parsePort(terminated, port: 8443, name: Self.site)?.isOSMates(
                FunnelRecord(name: Self.site)) == false)
        let web = Data(
            #"{"TCP":{"8443":{"HTTPS":true}},"Web":{"studio.tail1234.ts.net:8443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:3000"}}}}}"#
                .utf8)
        #expect(TailscaleCommand.parsePort(web, port: 8443, name: Self.site)?.servesWeb == true)
        let foreground = Data(#"{"Foreground":{"s1":{"TCP":{"8443":{"TCPForward":"127.0.0.1:7333"}}}}}"#.utf8)
        let session = try #require(TailscaleCommand.parsePort(foreground, port: 8443, name: Self.site))
        #expect(!session.isOSMates(FunnelRecord(name: Self.site)))
    }

    @Test func statusSaysWhetherThePolicyAllowsFunnel() throws {
        let allowed = Data(
            #"{"BackendState":"Running","Self":{"DNSName":"studio.tail1234.ts.net.","TailscaleIPs":["100.1.2.3"],"CapMap":{"funnel":null,"https":null}}}"#
                .utf8)
        #expect(try TailscaleCommand.parseStatus(allowed).canFunnel)
        let listed = Data(
            #"{"BackendState":"Running","Self":{"DNSName":"studio.tail1234.ts.net.","TailscaleIPs":["100.1.2.3"],"Capabilities":["funnel"]}}"#
                .utf8)
        #expect(try TailscaleCommand.parseStatus(listed).canFunnel)
        let none = Data(
            #"{"BackendState":"Running","Self":{"DNSName":"studio.tail1234.ts.net.","TailscaleIPs":["100.1.2.3"],"CapMap":{"https":[]}}}"#
                .utf8)
        #expect(try !TailscaleCommand.parseStatus(none).canFunnel)
    }
}
