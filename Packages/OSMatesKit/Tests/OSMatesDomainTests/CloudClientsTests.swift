import Foundation
import Testing

@testable import OSMatesDomain

// OAuth for cloud clients at the Funnel name (ADR-0194): the discovery documents, PKCE, the forms clients send, redirect
// URIs, registration, client ID metadata documents and the grants osmatesd keeps.
struct CloudClientsTests {
    static let site = TailnetName("studio.tail1234.ts.net")!

    static func object(_ data: Data) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test func theResourceAndServerMetadataPointAtTheFunnelAndTheTailnetPage() throws {
        let resource = try Self.object(OAuthMetadata.protectedResource(Self.site, macName: "Studio"))
        #expect(resource["resource"] as? String == "https://studio.tail1234.ts.net:8443/mcp")
        #expect(resource["authorization_servers"] as? [String] == ["https://studio.tail1234.ts.net:8443"])
        #expect(resource["scopes_supported"] as? [String] == ["mcp"])
        #expect(resource["bearer_methods_supported"] as? [String] == ["header"])

        let server = try Self.object(OAuthMetadata.authorizationServer(Self.site))
        #expect(server["issuer"] as? String == "https://studio.tail1234.ts.net:8443")
        #expect(server["authorization_endpoint"] as? String == "https://studio.tail1234.ts.net:7332/oauth/authorize")
        #expect(server["token_endpoint"] as? String == "https://studio.tail1234.ts.net:8443/oauth/token")
        #expect(server["registration_endpoint"] as? String == "https://studio.tail1234.ts.net:8443/oauth/register")
        #expect(server["code_challenge_methods_supported"] as? [String] == ["S256"])
        #expect(server["response_types_supported"] as? [String] == ["code"])
        #expect(server["grant_types_supported"] as? [String] == ["authorization_code", "refresh_token"])
        #expect(server["client_id_metadata_document_supported"] as? Bool == true)
        #expect(server["authorization_response_iss_parameter_supported"] as? Bool == true)
        #expect(
            server["token_endpoint_auth_methods_supported"] as? [String]
                == ["none", "client_secret_post", "client_secret_basic"])
        // The issuer's metadata is at the RFC 8414 well-known path of the Funnel name.
        #expect(
            CloudListener.issuer(Self.site) + CloudListener.serverMetadataPath == CloudListener.origin(Self.site)
                + "/.well-known/oauth-authorization-server")
        #expect(
            CloudListener.resourceMetadata(Self.site)
                == "https://studio.tail1234.ts.net:8443/.well-known/oauth-protected-resource/mcp")
    }

    @Test func theChallengeSaysWhereTheMetadataIsAndAnErrorOnlyForARefusedToken() {
        let plain = OAuthMetadata.challenge(Self.site, refusedToken: false)
        #expect(
            plain
                == #"Bearer resource_metadata="https://studio.tail1234.ts.net:8443/.well-known/oauth-protected-resource/mcp", scope="mcp""#
        )
        let refused = OAuthMetadata.challenge(Self.site, refusedToken: true)
        #expect(refused.hasPrefix(plain) && refused.contains(#"error="invalid_token""#))
    }

    // RFC 7636 appendix B.
    @Test func pkceTakesS256AndItsVerifierForm() {
        let verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
        let challenge = "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"
        #expect(PKCE.challenge(of: verifier) == challenge)
        #expect(PKCE.verifies(verifier, challenge))
        #expect(!PKCE.verifies(verifier + "a", challenge))
        #expect(!PKCE.verifies(verifier, verifier))
        #expect(!PKCE.isVerifier(String(repeating: "a", count: 42)))
        #expect(PKCE.isVerifier(String(repeating: "a", count: 128)))
        #expect(!PKCE.isVerifier(String(repeating: "a", count: 129)))
        #expect(!PKCE.isVerifier(String(repeating: "a", count: 42) + "/"))
        #expect(PKCE.isChallenge(challenge) && !PKCE.isChallenge(challenge + "A") && !PKCE.isChallenge("plain"))
    }

    @Test func aFormNamesEachParameterOnceButResource() throws {
        let parsed = try OAuthForm.parse("a=b+c&d=%2Fe%41&resource=x&resource=y&empty=")
        #expect(parsed["a"] == ["b c"] && parsed["d"] == ["/eA"] && parsed["resource"] == ["x", "y"])
        #expect(parsed["empty"] == [""])
        #expect(throws: OAuthError.self) { try OAuthForm.parse("a=1&a=2") }
        #expect(throws: OAuthError.self) { try OAuthForm.parse("a=%2") }
        #expect(throws: OAuthError.self) { try OAuthForm.parse("a=%0A") }
        #expect(throws: OAuthError.self) { try OAuthForm.parse("a=%FF") }
        #expect(throws: OAuthError.self) { try OAuthForm.parse("=1") }
        #expect(throws: OAuthError.self) {
            try OAuthForm.parse((0...OAuthForm.maximumParameters).map { "p\($0)=1" }.joined(separator: "&"))
        }
        #expect(OAuthForm.encode([("code", "a b/c"), ("state", "x&y")]) == "code=a%20b%2Fc&state=x%26y")
    }

    @Test func redirectURIsAreHTTPSOrLoopbackAndMatchExactlyButALoopbackPort() {
        #expect(OAuthRedirect.isAcceptable("https://claude.ai/api/mcp/auth_callback"))
        #expect(OAuthRedirect.isAcceptable("http://localhost:3000/callback"))
        #expect(OAuthRedirect.isAcceptable("http://127.0.0.1:1234/cb"))
        #expect(OAuthRedirect.isAcceptable("http://[::1]:1234/cb"))
        for refused in [
            "http://claude.ai/cb", "cursor://callback", "https://claude.ai/cb#x", "https://user:pw@claude.ai/cb",
            "https:///cb", "https://claude.ai/a b", "//claude.ai/cb", "", "https://*.claude.ai/cb",
        ] {
            #expect(!OAuthRedirect.isAcceptable(refused), "\(refused)")
        }
        #expect(OAuthRedirect.matches("https://claude.ai/cb", registered: "https://claude.ai/cb"))
        #expect(!OAuthRedirect.matches("https://claude.ai/cb2", registered: "https://claude.ai/cb"))
        #expect(!OAuthRedirect.matches("https://claude.ai:8443/cb", registered: "https://claude.ai/cb"))
        #expect(OAuthRedirect.matches("http://127.0.0.1:51000/cb", registered: "http://127.0.0.1/cb"))
        #expect(!OAuthRedirect.matches("http://127.0.0.1:51000/other", registered: "http://127.0.0.1/cb"))
        #expect(!OAuthRedirect.matches("http://localhost:51000/cb", registered: "http://localhost:3000/cb"))
        #expect(OAuthRedirect.host(of: "https://Claude.AI/cb") == "claude.ai")
        #expect(OAuthRedirect.host(of: "http://localhost:3000/cb") == "localhost:3000")
        #expect(OAuthRedirect.isLoopback("http://localhost:3000/cb") && !OAuthRedirect.isLoopback("https://claude.ai"))
        #expect(
            OAuthRedirect.appending("https://claude.ai/cb?x=1", [("code", "c")]) == "https://claude.ai/cb?x=1&code=c")
    }

    @Test func anAuthorizationRequestShowsAClientProblemAndRedirectsTheRest() throws {
        let resource = CloudListener.resource(Self.site)
        let challenge = "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"
        #expect(throws: OAuthError.self) { try OAuthAuthorization(query: "response_type=code") }
        #expect(throws: OAuthError.self) {
            try OAuthAuthorization(query: "client_id=a&state=" + String(repeating: "s", count: 1025))
        }
        let good = try OAuthAuthorization(
            query: "response_type=code&client_id=c&redirect_uri=https%3A%2F%2Fclaude.ai%2Fcb&state=s1"
                + "&code_challenge=\(challenge)&code_challenge_method=S256&resource="
                + OAuthForm.escaped(resource) + "&scope=mcp%20unknown")
        #expect(good.clientID == "c" && good.state == "s1")
        #expect(good.redirect(among: ["https://claude.ai/cb"]) == "https://claude.ai/cb")
        #expect(good.redirect(among: ["https://claude.ai/other"]) == nil)
        let checked = try good.check(resource: resource).get()
        #expect(checked.challenge == challenge && checked.scope == "mcp" && checked.resource == resource)

        let lone = try OAuthAuthorization(query: "client_id=c")
        #expect(lone.redirect(among: ["https://claude.ai/cb"]) == "https://claude.ai/cb")
        #expect(lone.redirect(among: ["https://a.example/cb", "https://b.example/cb"]) == nil)

        func code(_ query: String) -> OAuthError.Code? {
            guard case .failure(let error) = (try? OAuthAuthorization(query: query))?.check(resource: resource)
            else { return nil }
            return error.code
        }
        let base = "client_id=c&code_challenge=\(challenge)"
        #expect(code(base + "&code_challenge_method=S256") == .unsupportedResponseType)
        #expect(code("response_type=token&" + base + "&code_challenge_method=S256") == .unsupportedResponseType)
        #expect(code("response_type=code&client_id=c&code_challenge_method=S256") == .invalidRequest)
        #expect(code("response_type=code&" + base) == .invalidRequest)
        #expect(code("response_type=code&" + base + "&code_challenge_method=plain") == .invalidRequest)
        #expect(
            code(
                "response_type=code&" + base + "&code_challenge_method=S256&resource="
                    + OAuthForm.escaped("https://evil.example/mcp")) == .invalidTarget)
        #expect(
            code(
                "response_type=code&" + base + "&code_challenge_method=S256&resource="
                    + OAuthForm.escaped("HTTPS://Studio.tail1234.ts.net:8443/mcp/")) == nil)

        let answer = OAuthAuthorization.answer(
            "https://claude.ai/cb", code: "osc_x", state: "s1", issuer: CloudListener.issuer(Self.site))
        #expect(answer == "https://claude.ai/cb?code=osc_x&state=s1&iss=https%3A%2F%2Fstudio.tail1234.ts.net%3A8443")
        let denied = OAuthAuthorization.answer(
            "https://claude.ai/cb", error: OAuthError(.accessDenied, "No."), state: nil, issuer: "https://i")
        #expect(denied == "https://claude.ai/cb?error=access_denied&error_description=No.&iss=https%3A%2F%2Fi")
    }

    @Test func aTokenRequestNamesItsGrantAndOneWayOfAuthenticating() throws {
        let verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
        func parse(_ body: String, _ authorization: String? = nil) -> Result<CloudTokenRequest, OAuthError> {
            OAuthTokenForm.request(body: Data(body.utf8), authorization: authorization)
        }
        let exchange = try parse(
            "grant_type=authorization_code&code=osc_a&code_verifier=\(verifier)&client_id=c&redirect_uri=https%3A%2F%2Fx"
                + "&resource=https%3A%2F%2Fr"
        ).get()
        #expect(
            exchange.clientID == "c" && exchange.secret == nil && exchange.authMethod == .none
                && exchange.resource == "https://r")
        #expect(exchange.grant == .code(code: "osc_a", verifier: verifier, redirectURI: "https://x"))

        let basic = "Basic " + Data("osmc-1%3A:s%2Bt".utf8).base64EncodedString()
        let refresh = try parse("grant_type=refresh_token&refresh_token=osr_a&scope=mcp", basic).get()
        #expect(refresh.clientID == "osmc-1:" && refresh.secret == "s+t" && refresh.authMethod == .secretBasic)
        #expect(refresh.grant == .refresh(token: "osr_a", scope: "mcp"))
        let posted = try parse("grant_type=refresh_token&refresh_token=osr_a&client_id=c&client_secret=s").get()
        #expect(posted.secret == "s" && posted.authMethod == .secretPost)

        func code(_ result: Result<CloudTokenRequest, OAuthError>) -> OAuthError.Code? {
            if case .failure(let error) = result { error.code } else { nil }
        }
        #expect(code(parse("grant_type=password&client_id=c")) == .unsupportedGrantType)
        #expect(code(parse("client_id=c&refresh_token=x")) == .invalidRequest)
        #expect(code(parse("grant_type=authorization_code&client_id=c&code=a")) == .invalidRequest)
        #expect(code(parse("grant_type=authorization_code&client_id=c&code=a&code_verifier=short")) == .invalidRequest)
        #expect(code(parse("grant_type=refresh_token&client_id=c")) == .invalidRequest)
        #expect(code(parse("grant_type=refresh_token&refresh_token=a")) == .invalidClient)
        #expect(code(parse("grant_type=refresh_token&refresh_token=a&client_secret=s", basic)) == .invalidRequest)
        #expect(code(parse("grant_type=refresh_token&refresh_token=a&client_id=other", basic)) == .invalidRequest)
        #expect(code(parse("grant_type=refresh_token&refresh_token=a", "Bearer x")) == .invalidClient)
        #expect(
            code(parse("grant_type=refresh_token&refresh_token=a&client_id=c&resource=x&resource=y")) == .invalidTarget)
    }

    @Test func aRegistrationTakesRedirectURIsAndTheCodeFlowAlone() throws {
        func register(_ json: String) -> Result<CloudRegistration, OAuthError> {
            OAuthRegistration.request(Data(json.utf8))
        }
        let defaults = try register(#"{"redirect_uris":["https://claude.ai/cb"],"client_name":" Claude ","x":1}"#).get()
        #expect(defaults.name == "Claude" && defaults.authMethod == .secretBasic)
        let unnamed = try register(
            #"{"redirect_uris":["https://chatgpt.com/cb"],"token_endpoint_auth_method":"none","grant_types":["authorization_code","refresh_token"],"response_types":["code"]}"#
        ).get()
        #expect(unnamed.name == "chatgpt.com" && unnamed.authMethod == .none)

        func code(_ json: String) -> OAuthError.Code? {
            if case .failure(let error) = register(json) { error.code } else { nil }
        }
        #expect(code("[]") == .invalidClientMetadata)
        #expect(code(#"{"redirect_uris":[]}"#) == .invalidRedirectURI)
        #expect(code(#"{"redirect_uris":["http://claude.ai/cb"]}"#) == .invalidRedirectURI)
        #expect(code(#"{"redirect_uris":"https://claude.ai/cb"}"#) == .invalidClientMetadata)
        #expect(
            code(#"{"redirect_uris":["https://a.example/cb"],"token_endpoint_auth_method":"private_key_jwt"}"#)
                == .invalidClientMetadata)
        #expect(
            code(#"{"redirect_uris":["https://a.example/cb"],"grant_types":["implicit"]}"#) == .invalidClientMetadata)
        #expect(
            code(#"{"redirect_uris":["https://a.example/cb"],"response_types":["token"]}"#) == .invalidClientMetadata)
        #expect(
            code(#"{"redirect_uris":["https://a.example/cb"],"client_name":"\#(String(repeating: "x", count: 129))"}"#)
                == .invalidClientMetadata)

        let record = CloudClientRecord(
            name: "Claude", redirectURIs: ["https://claude.ai/cb"], authMethod: .secretPost,
            secret: RemoteTokenDigest(of: "oss_x"), registeredAt: Date(timeIntervalSince1970: 1))
        let response = try Self.object(OAuthRegistration.response(CloudRegistered(client: record, secret: "oss_x")))
        #expect(response["client_id"] as? String == record.id && response["client_secret"] as? String == "oss_x")
        #expect(response["client_secret_expires_at"] as? Int == 0 && response["client_id_issued_at"] as? Int == 1)
        #expect(response["token_endpoint_auth_method"] as? String == "client_secret_post")
        #expect(CloudClientRecord.isID(record.id) && !CloudClientRecord.isID("osmc-x"))
    }

    @Test func aMetadataDocumentIsItsOwnURLsAndPublic() throws {
        let url = "https://claude.ai/oauth/mcp-oauth-client-metadata"
        #expect(ClientMetadataDocument.isDocumentURL(url))
        for refused in [
            "http://claude.ai/x", "https://claude.ai", "https://claude.ai/", "https://claude.ai:8443/x",
            "https://1.2.3.4/x", "https://claude.ai/a/../b", "https://claude.ai/x#f", "https://u@claude.ai/x",
            "https://localhost/x", "https://claude.123/x",
        ] {
            #expect(!ClientMetadataDocument.isDocumentURL(refused), "\(refused)")
        }
        let document = #"{"client_id":"\#(url)","client_name":"Claude","redirect_uris":["https://claude.ai/cb"]}"#
        let client = try ClientMetadataDocument.client(Data(document.utf8), url: url).get()
        #expect(
            client.name == "Claude" && client.redirectURIs == ["https://claude.ai/cb"] && client.authMethod == .none)

        func code(_ json: String) -> OAuthError.Code? {
            if case .failure(let error) = ClientMetadataDocument.client(Data(json.utf8), url: url) {
                error.code
            } else {
                nil
            }
        }
        #expect(
            code(#"{"client_id":"https://evil.example/x","client_name":"C","redirect_uris":["https://a.b/c"]}"#)
                == .invalidClient)
        #expect(code(#"{"client_id":"\#(url)","redirect_uris":["https://a.b/c"]}"#) == .invalidClient)
        #expect(code(#"{"client_id":"\#(url)","client_name":"C","redirect_uris":["custom://cb"]}"#) == .invalidClient)
        #expect(
            code(
                #"{"client_id":"\#(url)","client_name":"C","redirect_uris":["https://a.b/c"],"token_endpoint_auth_method":"client_secret_basic"}"#
            ) == .invalidClient)
        #expect(code(String(repeating: " ", count: ClientMetadataDocument.maximumSize + 1)) == .invalidClient)
    }

    @Test func secretsKeepTheirPrefixAndAnErrorIsPrintableASCII() {
        for prefix in [CloudSecret.access, CloudSecret.refresh, CloudSecret.code, CloudSecret.clientSecret] {
            let secret = CloudSecret.make(prefix)
            #expect(secret.text.hasPrefix(prefix) && secret.text.count == 56)
            #expect(CloudSecret.parse(secret.text, prefix) != nil)
            #expect(
                CloudSecret.parse(secret.text, prefix == CloudSecret.access ? CloudSecret.refresh : CloudSecret.access)
                    == nil)
            #expect(!secret.description.contains(String(secret.text.dropFirst(4))))
        }
        #expect(RemoteTokenSecret.make().description == "osm_…")
        let error = OAuthError(.invalidRequest, "a \"quoted\" é\\ line\n")
        #expect(error.reason == "a quoted  line" && error.status == 400)
        #expect(OAuthError(.invalidClient, "x").status == 401)
    }

    @Test func theBookKeepsGrantsUsedAndDropsOldUnusedRegistrations() {
        let start = Date(timeIntervalSince1970: 2_000_000_000)
        var book = CloudClientBook()
        let facts = CloudClientFacts(
            clientID: "", name: "C", redirectHost: "c.example", documentHost: nil, localhostOnly: false)
        var used: CloudClientRecord?
        for index in 0..<CloudListener.maximumClients {
            let client = CloudClientRecord(
                name: "C\(index)", redirectURIs: ["https://c.example/cb"], authMethod: .none, secret: nil,
                registeredAt: start.addingTimeInterval(Double(index)))
            let admitted = book.admit(client, at: start)
            #expect(admitted)
            if index == 0 {
                used = client
            }
        }
        var granted = facts
        granted.clientID = used?.id ?? ""
        book.grants.append(
            CloudGrantRecord(
                grant: CloudGrant(
                    client: granted, profile: .operator, approvedWith: "iPhone", createdAt: start,
                    expiresAt: start.addingTimeInterval(60)),
                resource: "https://r", scope: "mcp", refresh: RemoteTokenDigest(of: "osr_r")))
        let late = CloudClientRecord(
            name: "late", redirectURIs: ["https://c.example/cb"], authMethod: .none, secret: nil, registeredAt: start)
        let admittedLate = book.admit(late, at: start)
        #expect(admittedLate)
        #expect(book.clients.count == CloudListener.maximumClients)
        #expect(book.client(used?.id ?? "") != nil && book.clients.contains { $0.name == "late" })
        #expect(!book.clients.contains { $0.name == "C1" })

        let day = start.addingTimeInterval(CloudListener.unusedClientLifetime + Double(CloudListener.maximumClients))
        let admittedLater = book.admit(late, at: day)
        #expect(admittedLater)
        #expect(book.clients.map(\.name).sorted() == ["C0", "late"])
        let early = book.sweep(at: start.addingTimeInterval(59))
        #expect(early.isEmpty)
        let ended = book.sweep(at: start.addingTimeInterval(60))
        #expect(ended.count == 1 && book.grants.isEmpty)
    }

    @Test func turningTheTailnetPageOffTakesCloudClientsWithIt() {
        let on = RemoteSettings(tailnet: true, cloudClients: true)
        #expect(RemoteSettingsChange(tailnet: false).applied(to: on) == RemoteSettings())
        #expect(RemoteSettingsChange(cloudClients: true).applied(to: RemoteSettings()) == RemoteSettings())
        #expect(RemoteSettingsChange(local: true).applied(to: on).cloudClients)
        #expect(on.servesAnything && RemoteSettings(cloudClients: true).servesAnything)
    }

    @Test func aConsentsLinkCarriesItsIDAlone() throws {
        let id = CloudConsentID()
        #expect(id.url.absoluteString == "osmates://cloud-client/\(id)")
        #expect(CloudConsentID(url: id.url) == id)
        #expect(CloudConsentID(url: try #require(URL(string: "osmates://cloud-client/\(id)?allow=1"))) == nil)
        #expect(CloudConsentID(url: try #require(URL(string: "osmates://approval/\(id)"))) == nil)
        #expect(CloudGrantID("grant-0123456789ab") != nil && CloudGrantID("grant-0123") == nil)
        let grant = CloudGrantID()
        #expect(RemoteCredentialID(clientKey: RemoteCredentialID.cloud(grant).clientKey) == .cloud(grant))
    }

    @Test func aCloudStateAndProblemEncodeTheirCase() throws {
        for state in [
            CloudState.off, .starting, .serving(Self.site), .failed(.funnelOff), .failed(.portInUse("a web server")),
            .failed(.tailnet(.httpsOff(Self.site))), .failed(.funnel("x")), .failed(.cannotListen("y")),
        ] {
            let data = try JSONEncoder().encode(state)
            #expect(try JSONDecoder().decode(CloudState.self, from: data) == state)
        }
        #expect(CloudState.serving(Self.site).url == "https://studio.tail1234.ts.net:8443/mcp")
    }
}
