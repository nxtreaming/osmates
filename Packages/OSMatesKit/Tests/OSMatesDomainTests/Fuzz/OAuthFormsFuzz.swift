import Foundation
import OSMatesTesting

@testable import OSMatesDomain

// What cloud clients send the authorization server from the internet: an authorization request's query, a token
// request's form and Basic header, a registration and a client ID metadata document. The first byte picks the parser;
// whatever it takes stays within this server's rules (ADR-0103, ADR-0194).
enum OAuthFormsFuzz {
    static let site = TailnetName("studio.tail1234.ts.net")
    static let documentURL = "https://claude.ai/oauth/mcp-oauth-client-metadata"

    static let target = FuzzTarget(
        name: "oauth-forms", maximumSize: 8192, words: [0, 1, 43, 128, 129, 1024, 2048],
        tokens: [
            "response_type=code", "client_id=", "redirect_uri=", "code_challenge=", "code_challenge_method=S256",
            "state=", "resource=", "scope=mcp", "grant_type=authorization_code", "grant_type=refresh_token",
            "code=osc_", "code_verifier=", "refresh_token=osr_", "client_secret=", "Basic ", "&", "=", "%2F", "%3A",
            "+", "https%3A%2F%2Fclaude.ai%2Fcb", "https://studio.tail1234.ts.net:8443/mcp", #""redirect_uris":["#,
            #""client_name":"#, #""token_endpoint_auth_method":"#, #""client_id":""#, "http://localhost:3000/cb",
            "https://claude.ai/cb",
        ].map { Array($0.utf8) },
        seeds: seeds
    ) { bytes in
        guard let site, let kind = bytes.first else { return }
        let rest = Data(bytes.dropFirst())
        let text = String(decoding: rest, as: UTF8.self)
        let resource = CloudListener.resource(site)
        switch kind % 5 {
        case 0:
            guard let request = try? OAuthAuthorization(query: text) else { return }
            if let redirect = request.redirectURI, request.redirect(among: [redirect]) != nil,
                !OAuthRedirect.isAcceptable(redirect)
            {
                fatalError("oauth-forms: a redirect URI this server doesn't take matched")
            }
            if case .success(let checked) = request.check(resource: resource) {
                guard PKCE.isChallenge(checked.challenge), checked.scope == CloudListener.scope,
                    checked.resource == resource
                else { fatalError("oauth-forms: a checked request outside its rules") }
            }
        case 1:
            let (body, header) = split(rest)
            guard case .success(let request) = OAuthTokenForm.request(body: body, authorization: header) else {
                return
            }
            if case .code(_, let verifier, _) = request.grant, !PKCE.isVerifier(verifier) {
                fatalError("oauth-forms: a code grant without a verifier's form")
            }
            if header != nil, request.authMethod != .secretBasic {
                fatalError("oauth-forms: a Basic header that isn't how the client authenticated")
            }
        case 2:
            guard case .success(let registration) = OAuthRegistration.request(rest) else { return }
            guard (1...OAuthRedirect.maximumPerClient).contains(registration.redirectURIs.count),
                registration.redirectURIs.allSatisfy(OAuthRedirect.isAcceptable),
                !registration.name.isEmpty, registration.name.count <= OAuthRegistration.maximumName
            else { fatalError("oauth-forms: a registration outside its rules") }
        case 3:
            guard case .success(let client) = ClientMetadataDocument.client(rest, url: documentURL) else { return }
            guard client.authMethod == .none, client.redirectURIs.allSatisfy(OAuthRedirect.isAcceptable) else {
                fatalError("oauth-forms: a document's client outside its rules")
            }
        default:
            if ClientMetadataDocument.isDocumentURL(text) {
                guard let components = URLComponents(string: text), components.scheme == "https",
                    components.port == nil, components.fragment == nil
                else { fatalError("oauth-forms: a document's URL outside its rules") }
            }
            if OAuthRedirect.isAcceptable(text) {
                guard let host = OAuthRedirect.host(of: text), !host.isEmpty else {
                    fatalError("oauth-forms: a redirect URI without a host")
                }
            }
            _ = OAuthResource.matches(text, resource)
        }
    }

    // A token request's body, then after a NUL its Authorization header.
    static func split(_ data: Data) -> (Data, String?) {
        guard let zero = data.firstIndex(of: 0) else { return (data, nil) }
        return (data[..<zero], String(decoding: data[data.index(after: zero)...], as: UTF8.self))
    }

    static func seed(_ label: String, _ kind: UInt8, _ text: String) -> FuzzSeed {
        FuzzSeed(label, [kind] + Array(text.utf8))
    }

    static let challenge = "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"
    static let verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"

    static let seeds: [FuzzSeed] = [
        seed(
            "authorize", 0,
            "response_type=code&client_id=osmc-0123456789abcdef0123456789abcdef&redirect_uri=https%3A%2F%2Fclaude.ai%2Fcb"
                + "&code_challenge=\(challenge)&code_challenge_method=S256&state=s&resource="
                + "https%3A%2F%2Fstudio.tail1234.ts.net%3A8443%2Fmcp&scope=mcp"),
        seed("token-code", 1, "grant_type=authorization_code&code=osc_x&code_verifier=\(verifier)&client_id=c"),
        FuzzSeed(
            "token-basic",
            [1] + Array("grant_type=refresh_token&refresh_token=osr_x".utf8) + [0]
                + Array(("Basic " + Data("c:oss_x".utf8).base64EncodedString()).utf8)),
        seed("register", 2, #"{"redirect_uris":["https://claude.ai/cb"],"client_name":"Claude"}"#),
        seed(
            "document", 3,
            #"{"client_id":"\#(documentURL)","client_name":"Claude","redirect_uris":["http://localhost:3000/cb"]}"#),
        seed("uri", 4, "https://claude.ai/oauth/mcp-oauth-client-metadata"),
    ]
}
