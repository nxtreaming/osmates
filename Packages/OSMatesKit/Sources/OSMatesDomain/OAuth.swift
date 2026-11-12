import CryptoKit
import Foundation

// An OAuth error as the token, registration and authorization endpoints write it: RFC 6749 sections 4.1.2.1 and 5.2,
// RFC 7591 section 3.2.2 and RFC 8707 section 2.
public struct OAuthError: Error, Codable, Hashable, Sendable, CustomStringConvertible {
    public enum Code: String, Codable, Hashable, Sendable, CaseIterable {
        case invalidRequest = "invalid_request"
        case invalidClient = "invalid_client"
        case invalidGrant = "invalid_grant"
        case unauthorizedClient = "unauthorized_client"
        case unsupportedGrantType = "unsupported_grant_type"
        case unsupportedResponseType = "unsupported_response_type"
        case invalidScope = "invalid_scope"
        case invalidTarget = "invalid_target"
        case accessDenied = "access_denied"
        case serverError = "server_error"
        case temporarilyUnavailable = "temporarily_unavailable"
        case invalidRedirectURI = "invalid_redirect_uri"
        case invalidClientMetadata = "invalid_client_metadata"
    }

    public var code: Code
    // RFC 6749 section 5.2: printable ASCII without `"` or `\`.
    public var reason: String

    public init(_ code: Code, _ reason: String) {
        self.code = code
        self.reason = String(
            reason.unicodeScalars.filter { (0x20...0x7E).contains($0.value) && $0 != "\"" && $0 != "\\" }.prefix(256)
                .map(Character.init))
    }

    public var description: String { "\(code.rawValue): \(reason)" }

    // A wrong client at the token endpoint is 401; every other refusal 400.
    public var status: Int { code == .invalidClient ? 401 : 400 }

    public var json: Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return (try? encoder.encode(["error": code.rawValue, "error_description": reason])) ?? Data()
    }
}

// application/x-www-form-urlencoded: `+` is a space and `%XX` a byte, the result UTF-8. Each name comes once (RFC 6749
// section 3.1) but `resource`, which RFC 8707 section 2 lets a client repeat.
public enum OAuthForm {
    public static let maximumParameters = 32
    public static let maximumLength = 16 * 1024
    static let repeatable: Set<String> = ["resource"]

    public static func parse(_ text: some StringProtocol) throws(OAuthError) -> [String: [String]] {
        guard text.utf8.count <= maximumLength else { throw OAuthError(.invalidRequest, "The request is too long.") }
        var parameters: [String: [String]] = [:]
        var count = 0
        for piece in text.split(separator: "&", omittingEmptySubsequences: true) {
            count += 1
            guard count <= maximumParameters else { throw OAuthError(.invalidRequest, "Too many parameters.") }
            let pair = piece.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard let name = decode(pair[0]), !name.isEmpty, let value = decode(pair.count == 2 ? pair[1] : "")
            else { throw OAuthError(.invalidRequest, "A parameter isn't form-encoded UTF-8.") }
            if parameters[name] != nil, !repeatable.contains(name) {
                throw OAuthError(.invalidRequest, "The parameter \(name) is sent more than once.")
            }
            parameters[name, default: []].append(value)
        }
        return parameters
    }

    // Nil for a `%` without two hexadecimal digits, a control character or bytes that aren't UTF-8.
    public static func decode(_ text: some StringProtocol) -> String? {
        var bytes: [UInt8] = []
        var iterator = Array(text.utf8).makeIterator()
        while let byte = iterator.next() {
            switch byte {
            case UInt8(ascii: "+"): bytes.append(0x20)
            case UInt8(ascii: "%"):
                guard let high = iterator.next().flatMap(hex), let low = iterator.next().flatMap(hex) else {
                    return nil
                }
                bytes.append(high << 4 | low)
            default: bytes.append(byte)
            }
        }
        guard let decoded = String(validating: bytes, as: UTF8.self),
            !decoded.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
        else { return nil }
        return decoded
    }

    private static func hex(_ byte: UInt8) -> UInt8? {
        switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): byte - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): byte - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): byte - UInt8(ascii: "A") + 10
        default: nil
        }
    }

    // Everything but RFC 3986's unreserved characters is percent-encoded.
    public static func encode(_ pairs: [(String, String)]) -> String {
        pairs.map { escaped($0.0) + "=" + escaped($0.1) }.joined(separator: "&")
    }

    public static func escaped(_ text: String) -> String {
        var out = ""
        for byte in text.utf8 {
            if isUnreserved(byte) {
                out.unicodeScalars.append(Unicode.Scalar(byte))
            } else {
                out += String(format: "%%%02X", byte)
            }
        }
        return out
    }

    static func isUnreserved(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"),
            UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"), UInt8(ascii: "."), UInt8(ascii: "_"),
            UInt8(ascii: "~"):
            true
        default: false
        }
    }

    // One value of a name that comes once.
    static func single(_ parameters: [String: [String]], _ name: String) throws(OAuthError) -> String? {
        guard let values = parameters[name] else { return nil }
        guard values.count == 1, let value = values.first else {
            throw OAuthError(.invalidRequest, "The parameter \(name) is sent more than once.")
        }
        return value.isEmpty ? nil : value
    }
}

// Proof Key for Code Exchange with S256 alone (RFC 7636, OAuth 2.1 section 4.1.1).
public enum PKCE {
    public static let method = "S256"

    // 43 to 128 of ALPHA, DIGIT, `-`, `.`, `_` and `~` (RFC 7636 section 4.1).
    public static func isVerifier(_ text: String) -> Bool {
        (43...128).contains(text.utf8.count) && text.utf8.allSatisfy(OAuthForm.isUnreserved)
    }

    // A SHA-256 in base64url without padding: 43 characters.
    public static func isChallenge(_ text: String) -> Bool {
        text.utf8.count == 43 && Base64URL.decode(text)?.count == 32
    }

    public static func challenge(of verifier: String) -> String {
        Base64URL.encode(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    // Both sides are public once the code is redeemed, but the compare takes the same time wherever they differ.
    public static func verifies(_ verifier: String, _ challenge: String) -> Bool {
        guard isVerifier(verifier), isChallenge(challenge) else { return false }
        let left = Array(Self.challenge(of: verifier).utf8)
        let right = Array(challenge.utf8)
        guard left.count == right.count else { return false }
        return zip(left, right).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
}

// Redirect URIs: https, or http to a loopback address, with no fragment or user info (MCP authorization's
// communication security, OAuth 2.1 sections 2.3 and 8.4.2). A registered URI matches exactly, a loopback IP's port
// aside.
public enum OAuthRedirect {
    public static let maximumLength = 2048
    public static let maximumPerClient = 8
    static let loopbackIPs: Set<String> = ["127.0.0.1", "::1"]

    struct Parts {
        var scheme: String
        var host: String
        var port: Int?
        var rest: String
    }

    static func parts(_ uri: String) -> Parts? {
        guard (1...maximumLength).contains(uri.utf8.count), uri.utf8.allSatisfy({ (0x21...0x7E).contains($0) }),
            let components = URLComponents(string: uri), let scheme = components.scheme?.lowercased(),
            let host = components.host?.lowercased(), !host.isEmpty, components.user == nil,
            components.password == nil, components.fragment == nil, !uri.contains("#")
        else { return nil }
        var rest = components
        rest.scheme = nil
        rest.host = nil
        rest.port = nil
        return Parts(scheme: scheme, host: host, port: components.port, rest: rest.string ?? "")
    }

    public static func isAcceptable(_ uri: String) -> Bool {
        guard let parts = parts(uri) else { return false }
        switch parts.scheme {
        case "https": return !parts.host.contains("*")
        case "http": return isLoopbackHost(parts.host)
        default: return false
        }
    }

    static func isLoopbackHost(_ host: String) -> Bool {
        host == "localhost" || loopbackIPs.contains(host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")))
    }

    public static func isLoopback(_ uri: String) -> Bool {
        parts(uri).map { isLoopbackHost($0.host) } ?? false
    }

    // `claude.ai`, or `localhost:3000`: what the person reads before a code goes there.
    public static func host(of uri: String) -> String? {
        guard let parts = parts(uri) else { return nil }
        let host = parts.host.contains(":") ? "[\(parts.host)]" : parts.host
        guard let port = parts.port, port != (parts.scheme == "https" ? 443 : 80) else { return host }
        return "\(host):\(port)"
    }

    public static func matches(_ requested: String, registered: String) -> Bool {
        guard isAcceptable(requested), isAcceptable(registered) else { return false }
        if requested == registered { return true }
        guard let asked = parts(requested), let known = parts(registered), asked.scheme == "http",
            known.scheme == "http", loopbackIPs.contains(asked.host.trimmingCharacters(in: ["[", "]"]))
        else { return false }
        return asked.host == known.host && asked.rest == known.rest
    }

    // The query keeps what the URI had, then the answer's parameters.
    public static func appending(_ uri: String, _ parameters: [(String, String)]) -> String {
        let query = OAuthForm.encode(parameters)
        return uri + (uri.contains("?") ? (uri.hasSuffix("?") || uri.hasSuffix("&") ? "" : "&") : "?") + query
    }
}

// An authorization request's query, read in two steps: the client and its redirect URI first, whose problems the page
// shows and never redirects (RFC 6749 section 4.1.2.1), then the rest, whose problems go back to the client.
public struct OAuthAuthorization: Hashable, Sendable {
    public var clientID: String
    public var redirectURI: String?
    public var state: String?
    var parameters: [String: [String]]

    public static let maximumState = 1024

    public init(query: String) throws(OAuthError) {
        let parameters = try OAuthForm.parse(query)
        guard let clientID = try OAuthForm.single(parameters, "client_id"), clientID.utf8.count <= 2048 else {
            throw OAuthError(.invalidRequest, "The request names no client.")
        }
        self.clientID = clientID
        redirectURI = try OAuthForm.single(parameters, "redirect_uri")
        let state = try OAuthForm.single(parameters, "state")
        guard (state?.utf8.count ?? 0) <= Self.maximumState else {
            throw OAuthError(.invalidRequest, "The state is too long.")
        }
        self.state = state
        self.parameters = parameters
    }

    // The registered URI the code goes to: the one asked for, or the only one there is.
    public func redirect(among registered: [String]) -> String? {
        guard let redirectURI else { return registered.count == 1 ? registered.first : nil }
        return registered.contains { OAuthRedirect.matches(redirectURI, registered: $0) } ? redirectURI : nil
    }

    public struct Checked: Hashable, Sendable {
        public var challenge: String
        public var scope: String
        public var resource: String
    }

    // Code with S256, a resource that is this server's or none, and a scope this server knows of: unknown scopes are
    // left out, as RFC 6749 section 3.3 lets a server do.
    public func check(resource ours: String) -> Result<Checked, OAuthError> {
        do {
            guard try OAuthForm.single(parameters, "response_type") == "code" else {
                return .failure(OAuthError(.unsupportedResponseType, "This server issues authorization codes only."))
            }
            guard let challenge = try OAuthForm.single(parameters, "code_challenge"), PKCE.isChallenge(challenge)
            else { return .failure(OAuthError(.invalidRequest, "A code_challenge with S256 is required.")) }
            guard try OAuthForm.single(parameters, "code_challenge_method") == PKCE.method else {
                return .failure(OAuthError(.invalidRequest, "Only the S256 code challenge method is supported."))
            }
            guard OAuthResource.allMatch(parameters["resource"] ?? [], ours) else {
                return .failure(OAuthError(.invalidTarget, "This server issues tokens for \(ours) only."))
            }
            return .success(
                Checked(challenge: challenge, scope: CloudListener.scope, resource: ours))
        } catch {
            return .failure(error)
        }
    }

    // The client's redirect with the answer, the issuer included (RFC 9207 section 2).
    public static func answer(
        _ redirect: String, code: String? = nil, error: OAuthError? = nil, state: String?, issuer: String
    ) -> String {
        var parameters: [(String, String)] = []
        if let code {
            parameters.append(("code", code))
        }
        if let error {
            parameters.append(("error", error.code.rawValue))
            parameters.append(("error_description", error.reason))
        }
        if let state {
            parameters.append(("state", state))
        }
        parameters.append(("iss", issuer))
        return OAuthRedirect.appending(redirect, parameters)
    }
}

// RFC 8707 resource indicators against this server's canonical URI: scheme and host compare without case, and a
// trailing slash is the same URI.
public enum OAuthResource {
    public static func matches(_ asked: String, _ ours: String) -> Bool {
        guard let left = canonical(asked), let right = canonical(ours) else { return false }
        return left == right
    }

    static func allMatch(_ asked: [String], _ ours: String) -> Bool {
        asked.allSatisfy { matches($0, ours) }
    }

    static func canonical(_ uri: String) -> String? {
        guard uri.utf8.count <= 2048, let components = URLComponents(string: uri),
            let scheme = components.scheme?.lowercased(), scheme == "https", let host = components.host?.lowercased(),
            components.fragment == nil, components.user == nil, components.password == nil
        else { return nil }
        let port = components.port.map { $0 == 443 ? "" : ":\($0)" } ?? ""
        var path = components.percentEncodedPath
        if path.hasSuffix("/") { path.removeLast() }
        let query = components.percentEncodedQuery.map { "?" + $0 } ?? ""
        return "\(scheme)://\(host)\(port)\(path)\(query)"
    }
}

// A token request's body and its Authorization header (RFC 6749 sections 2.3.1, 4.1.3 and 6, RFC 7636 section 4.5).
public enum OAuthTokenForm {
    public static func request(body: Data, authorization: String?) -> Result<CloudTokenRequest, OAuthError> {
        do {
            guard let text = String(data: body, encoding: .utf8) else {
                throw OAuthError(.invalidRequest, "The body isn't UTF-8.")
            }
            let parameters = try OAuthForm.parse(text)
            let (clientID, secret, method) = try client(parameters, authorization: authorization)
            let resources = parameters["resource"] ?? []
            guard Set(resources).count <= 1 else {
                throw OAuthError(.invalidTarget, "A token is for one resource.")
            }
            let grant: CloudTokenRequest.Grant
            switch try OAuthForm.single(parameters, "grant_type") {
            case "authorization_code":
                guard let code = try OAuthForm.single(parameters, "code") else {
                    throw OAuthError(.invalidRequest, "The request has no code.")
                }
                guard let verifier = try OAuthForm.single(parameters, "code_verifier"), PKCE.isVerifier(verifier)
                else { throw OAuthError(.invalidRequest, "A code_verifier is required.") }
                grant = .code(
                    code: code, verifier: verifier, redirectURI: try OAuthForm.single(parameters, "redirect_uri"))
            case "refresh_token":
                guard let token = try OAuthForm.single(parameters, "refresh_token") else {
                    throw OAuthError(.invalidRequest, "The request has no refresh_token.")
                }
                grant = .refresh(token: token, scope: try OAuthForm.single(parameters, "scope"))
            case nil:
                throw OAuthError(.invalidRequest, "The request has no grant_type.")
            default:
                throw OAuthError(
                    .unsupportedGrantType, "This server takes authorization_code and refresh_token grants.")
            }
            return .success(
                CloudTokenRequest(
                    clientID: clientID, secret: secret, authMethod: method, resource: resources.first, grant: grant))
        } catch let error as OAuthError {
            return .failure(error)
        } catch {
            return .failure(OAuthError(.invalidRequest, "The request can't be read."))
        }
    }

    // One way of authenticating at a time: HTTP Basic with both form-encoded, or the body's client_id and maybe its
    // client_secret.
    static func client(_ parameters: [String: [String]], authorization: String?) throws(OAuthError) -> (
        String, String?, CloudClientAuthMethod
    ) {
        let bodyID = try OAuthForm.single(parameters, "client_id")
        let bodySecret = try OAuthForm.single(parameters, "client_secret")
        if let authorization {
            let parts = authorization.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
            guard parts.count == 2, parts[0].caseInsensitiveCompare("Basic") == .orderedSame,
                let decoded = Data(base64Encoded: String(parts[1]).trimmingCharacters(in: .whitespaces)),
                let pair = String(data: decoded, encoding: .utf8), let colon = pair.firstIndex(of: ":"),
                let id = OAuthForm.decode(pair[..<colon]), !id.isEmpty,
                let secret = OAuthForm.decode(pair[pair.index(after: colon)...]), !secret.isEmpty
            else { throw OAuthError(.invalidClient, "The Authorization header isn't a client's Basic credentials.") }
            guard bodySecret == nil else {
                throw OAuthError(.invalidRequest, "A client authenticates one way at a time.")
            }
            if let bodyID, bodyID != id {
                throw OAuthError(.invalidRequest, "The client_id differs from the Authorization header's.")
            }
            return (id, secret, .secretBasic)
        }
        guard let bodyID, bodyID.utf8.count <= 2048 else {
            throw OAuthError(.invalidClient, "The request names no client.")
        }
        return (bodyID, bodySecret, bodySecret == nil ? .none : .secretPost)
    }
}

// RFC 7591 section 2: what this server keeps of a registration, and what it answers in section 3.2.1.
public enum OAuthRegistration {
    public static let maximumName = 128
    static let grantTypes: Set<String> = ["authorization_code", "refresh_token"]

    struct Metadata: Decodable {
        var redirectURIs: [String]?
        var tokenEndpointAuthMethod: String?
        var grantTypes: [String]?
        var responseTypes: [String]?
        var clientName: String?

        enum CodingKeys: String, CodingKey {
            case redirectURIs = "redirect_uris"
            case tokenEndpointAuthMethod = "token_endpoint_auth_method"
            case grantTypes = "grant_types"
            case responseTypes = "response_types"
            case clientName = "client_name"
        }
    }

    public static func request(_ body: Data) -> Result<CloudRegistration, OAuthError> {
        guard body.count <= CloudListener.maximumOAuthBody,
            (try? JSONSerialization.jsonObject(with: body)) is [String: Any],
            let metadata = try? JSONDecoder().decode(Metadata.self, from: body)
        else {
            return .failure(
                OAuthError(.invalidClientMetadata, "The registration isn't a JSON object of client metadata."))
        }
        guard let uris = metadata.redirectURIs, (1...OAuthRedirect.maximumPerClient).contains(uris.count),
            uris.allSatisfy(OAuthRedirect.isAcceptable)
        else {
            return .failure(
                OAuthError(
                    .invalidRedirectURI,
                    "Give 1 to \(OAuthRedirect.maximumPerClient) redirect URIs, each https or http to localhost."))
        }
        // RFC 7591 section 2: an omitted method is client_secret_basic.
        guard let method = CloudClientAuthMethod(rawValue: metadata.tokenEndpointAuthMethod ?? "client_secret_basic")
        else {
            return .failure(
                OAuthError(
                    .invalidClientMetadata,
                    "token_endpoint_auth_method is none, client_secret_post or client_secret_basic."))
        }
        guard (metadata.grantTypes ?? ["authorization_code"]).allSatisfy(grantTypes.contains),
            metadata.grantTypes.map({ $0.contains("authorization_code") }) ?? true
        else {
            return .failure(
                OAuthError(.invalidClientMetadata, "This server takes authorization_code and refresh_token grants."))
        }
        guard metadata.responseTypes.map({ $0 == ["code"] }) ?? true else {
            return .failure(OAuthError(.invalidClientMetadata, "This server issues authorization codes only."))
        }
        let given = (metadata.clientName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard given.count <= maximumName, !GuestText.hasControlCharacters(given) else {
            return .failure(
                OAuthError(.invalidClientMetadata, "client_name is at most \(maximumName) printable characters."))
        }
        let name = given.isEmpty ? (OAuthRedirect.host(of: uris[0]) ?? "Client") : given
        return .success(CloudRegistration(name: name, redirectURIs: uris, authMethod: method))
    }

    public static func response(_ registered: CloudRegistered) -> Data {
        var body: [String: Any] = [
            "client_id": registered.client.id,
            "client_id_issued_at": Int(registered.client.registeredAt.timeIntervalSince1970),
            "client_name": registered.client.name,
            "redirect_uris": registered.client.redirectURIs,
            "grant_types": ["authorization_code", "refresh_token"],
            "response_types": ["code"],
            "token_endpoint_auth_method": registered.client.authMethod.rawValue,
        ]
        if let secret = registered.secret {
            body["client_secret"] = secret
            body["client_secret_expires_at"] = 0
        }
        return (try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys, .withoutEscapingSlashes]))
            ?? Data()
    }
}

// A client ID that is the URL of its own metadata document (draft-ietf-oauth-client-id-metadata-document-00), which
// MCP's authorization prefers to registration.
public enum ClientMetadataDocument {
    public static let maximumSize = 16 * 1024

    // https, a DNS name, the default port, a path, no fragment, user info or dot segments (section 3). The default port
    // and a name rather than an address narrow what a client's URL can make this Mac fetch.
    public static func isDocumentURL(_ text: String) -> Bool {
        guard text.utf8.count <= 2048, text.utf8.allSatisfy({ (0x21...0x7E).contains($0) }),
            let components = URLComponents(string: text), components.scheme == "https",
            let host = components.host, isDNSName(host), components.port == nil, components.user == nil,
            components.password == nil, components.fragment == nil, !text.contains("#")
        else { return false }
        let path = components.percentEncodedPath
        guard path.count > 1, path.hasPrefix("/") else { return false }
        let segments = path.split(separator: "/", omittingEmptySubsequences: false)
        return !segments.contains { $0 == "." || $0 == ".." || $0.lowercased() == "%2e" || $0.lowercased() == "%2e%2e" }
    }

    static func isDNSName(_ host: String) -> Bool {
        let labels = host.lowercased().split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2, host.utf8.count <= 253, IPAddress(host) == nil else { return false }
        return labels.allSatisfy { label in
            (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-"
                && label.utf8.allSatisfy {
                    (UInt8(ascii: "a")...UInt8(ascii: "z")).contains($0)
                        || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) || $0 == UInt8(ascii: "-")
                }
        } && labels.last.map { !$0.allSatisfy(\.isNumber) } == true
    }

    struct Document: Decodable {
        var clientID: String?
        var clientName: String?
        var redirectURIs: [String]?
        var tokenEndpointAuthMethod: String?

        enum CodingKeys: String, CodingKey {
            case clientID = "client_id"
            case clientName = "client_name"
            case redirectURIs = "redirect_uris"
            case tokenEndpointAuthMethod = "token_endpoint_auth_method"
        }
    }

    // The document's own client_id, a name and redirect URIs; a public client only, since no secret can be shared with
    // a document's client (section 5.1) and this server checks no private_key_jwt.
    public static func client(_ data: Data, url: String) -> Result<CloudRegistration, OAuthError> {
        guard data.count <= maximumSize, (try? JSONSerialization.jsonObject(with: data)) is [String: Any],
            let document = try? JSONDecoder().decode(Document.self, from: data)
        else { return .failure(OAuthError(.invalidClient, "The client's metadata document isn't a JSON object.")) }
        guard document.clientID == url else {
            return .failure(OAuthError(.invalidClient, "The client's metadata document names another client_id."))
        }
        let name = (document.clientName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...OAuthRegistration.maximumName).contains(name.count), !GuestText.hasControlCharacters(name) else {
            return .failure(OAuthError(.invalidClient, "The client's metadata document has no client_name."))
        }
        guard let uris = document.redirectURIs, (1...OAuthRedirect.maximumPerClient).contains(uris.count),
            uris.allSatisfy(OAuthRedirect.isAcceptable)
        else {
            return .failure(
                OAuthError(.invalidClient, "The client's metadata document has no redirect URI this server takes."))
        }
        guard (document.tokenEndpointAuthMethod ?? "none") == "none" else {
            return .failure(
                OAuthError(.invalidClient, "This server takes public clients from metadata documents only."))
        }
        return .success(CloudRegistration(name: name, redirectURIs: uris, authMethod: .none))
    }
}

// The discovery documents and the resource's challenge (RFC 9728 sections 2, 3.2 and 5.1, RFC 8414 section 2, RFC 6750
// section 3).
public enum OAuthMetadata {
    public static func protectedResource(_ name: TailnetName, macName: String) -> Data {
        encoded([
            "resource": CloudListener.resource(name),
            "authorization_servers": [CloudListener.issuer(name)],
            "scopes_supported": [CloudListener.scope],
            "bearer_methods_supported": ["header"],
            "resource_name": "OSMates on \(GuestText.printable(macName))",
        ])
    }

    // The authorization endpoint is on the tailnet page, where the person's passkey signs in; the rest is at the
    // Funnel name.
    public static func authorizationServer(_ name: TailnetName) -> Data {
        encoded([
            "issuer": CloudListener.issuer(name),
            "authorization_endpoint": CloudListener.authorizationEndpoint(name),
            "token_endpoint": CloudListener.tokenEndpoint(name),
            "registration_endpoint": CloudListener.registrationEndpoint(name),
            "response_types_supported": ["code"],
            "response_modes_supported": ["query"],
            "grant_types_supported": ["authorization_code", "refresh_token"],
            "code_challenge_methods_supported": [PKCE.method],
            "token_endpoint_auth_methods_supported": CloudClientAuthMethod.allCases.map(\.rawValue),
            "scopes_supported": [CloudListener.scope, CloudListener.offlineScope],
            "client_id_metadata_document_supported": true,
            "authorization_response_iss_parameter_supported": true,
        ])
    }

    // An error only for a token that was sent and refused (RFC 6750 section 3.1).
    public static func challenge(_ name: TailnetName, refusedToken: Bool) -> String {
        var value =
            #"Bearer resource_metadata="\#(CloudListener.resourceMetadata(name))", scope="\#(CloudListener.scope)""#
        if refusedToken {
            value += #", error="invalid_token", error_description="The access token is unknown, expired or revoked.""#
        }
        return value
    }

    static func encoded(_ object: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]))
            ?? Data()
    }
}

// Cloud Clients' secrets: `osm_`'s form under their own prefixes, 256 random bits, kept only as SHA-256 digests.
public enum CloudSecret {
    public static let access = "osa_"
    public static let refresh = "osr_"
    public static let code = "osc_"
    public static let clientSecret = "oss_"

    public static func make(_ prefix: String) -> RemoteTokenSecret {
        RemoteTokenSecret.make(prefix: prefix)
    }

    public static func parse(_ text: String, _ prefix: String) -> RemoteTokenSecret? {
        RemoteTokenSecret(text, prefix: prefix)
    }
}
