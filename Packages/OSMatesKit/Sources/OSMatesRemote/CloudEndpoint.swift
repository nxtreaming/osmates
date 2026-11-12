import Foundation
import OSMatesApplication
import OSMatesDomain

// What the Funnel name serves, without sockets: MCP at `/mcp` for access tokens bound to it, the discovery documents
// of RFC 9728 and RFC 8414, client registration (RFC 7591) and the token endpoint (ADR-0194). The authorization
// endpoint is the tailnet page's. Host must be the Funnel name; a request that carries an Origin carries this one.
public final class CloudEndpoint: RemoteEndpoint, Sendable {
    public let site: TailnetName
    private let macName: String
    private let mcp: any RemoteEndpoint
    private let service: any CloudClientHelperService
    private let unauthenticated: RateLimit

    public init(
        site: TailnetName, macName: String, mcp: any RemoteEndpoint, service: any CloudClientHelperService,
        clock: @escaping @Sendable () -> ContinuousClock.Instant = { .now }
    ) {
        self.site = site
        self.macName = macName
        self.mcp = mcp
        self.service = service
        unauthenticated = RateLimit(perSecond: CloudListener.unauthenticatedPerSecond, clock: clock)
    }

    static let metadataPaths: Set<String> = [
        CloudListener.resourceMetadataPath, CloudListener.rootResourceMetadataPath, CloudListener.serverMetadataPath,
    ]

    // MARK: - Before the body

    public func screen(_ head: HTTPHead) -> HTTPAnswer? {
        guard head.values("Host").count == 1, head.value("Host")?.lowercased() == CloudListener.host(site) else {
            return Self.error(421, .invalidRequest, "This server answers at \(CloudListener.host(site)) only.")
        }
        let path = head.path
        if path == CloudListener.mcpPath {
            return mcp.screen(head)
        }
        let origins = head.values("Origin")
        guard origins.isEmpty || origins == [CloudListener.origin(site)] else {
            return Self.error(403, .invalidRequest, "This server takes no requests from that origin.")
        }
        if Self.metadataPaths.contains(path) {
            return head.method == "GET" ? nil : HTTPAnswer(status: 405, fields: [HTTPField("Allow", "GET")])
        }
        guard path == CloudListener.tokenPath || path == CloudListener.registrationPath else {
            return HTTPAnswer(status: 404)
        }
        guard head.method == "POST" else { return HTTPAnswer(status: 405, fields: [HTTPField("Allow", "POST")]) }
        guard head.values("Content-Length").count == 1, let text = head.value("Content-Length"), text.isASCIIDigits(),
            let length = Int(text)
        else { return HTTPAnswer(status: 411) }
        guard length <= CloudListener.maximumOAuthBody else { return HTTPAnswer(status: 413) }
        let type = head.value("Content-Type")?.split(separator: ";").first?.trimmingCharacters(in: .whitespaces)
            .lowercased()
        let wanted = path == CloudListener.tokenPath ? "application/x-www-form-urlencoded" : "application/json"
        guard type == wanted else {
            return Self.error(415, .invalidRequest, "This endpoint takes \(wanted).")
        }
        return nil
    }

    // MARK: - Routes

    public func respond(to head: HTTPHead, body: Data, peer: String) async -> HTTPReply {
        if let refusal = screen(head) {
            return .answer(refusal)
        }
        if head.path == CloudListener.mcpPath {
            return await mcp.respond(to: head, body: body, peer: peer)
        }
        guard unauthenticated.admit() else {
            return .answer(HTTPAnswer(status: 429, fields: [HTTPField("Retry-After", "1")]))
        }
        switch head.path {
        case CloudListener.resourceMetadataPath, CloudListener.rootResourceMetadataPath:
            return .answer(Self.document(OAuthMetadata.protectedResource(site, macName: macName)))
        case CloudListener.serverMetadataPath:
            return .answer(Self.document(OAuthMetadata.authorizationServer(site)))
        case CloudListener.registrationPath:
            return .answer(await register(body))
        default:
            return .answer(await token(body, authorization: head.value("Authorization")))
        }
    }

    // RFC 7591 section 3: 201 with the client's metadata and, for a confidential client, its secret this once.
    private func register(_ body: Data) async -> HTTPAnswer {
        switch OAuthRegistration.request(body) {
        case .failure(let error):
            return Self.error(400, error)
        case .success(let registration):
            do {
                let registered = try await service.registerCloudClient(registration)
                return HTTPAnswer(
                    status: 201, fields: Self.noStore + [HTTPField("Content-Type", "application/json")],
                    body: OAuthRegistration.response(registered))
            } catch {
                return Self.error(503, .temporarilyUnavailable, Self.message(error))
            }
        }
    }

    // RFC 6749 section 5: tokens, or the error a client can act on; a wrong client is 401.
    private func token(_ body: Data, authorization: String?) async -> HTTPAnswer {
        let request: CloudTokenRequest
        switch OAuthTokenForm.request(body: body, authorization: authorization) {
        case .failure(let error): return Self.error(error.status, error, basic: authorization != nil)
        case .success(let parsed): request = parsed
        }
        do {
            switch try await service.cloudToken(request) {
            case .refused(let error):
                return Self.error(error.status, error, basic: request.authMethod == .secretBasic)
            case .issued(let tokens):
                let object: [String: Any] = [
                    "access_token": tokens.accessToken, "token_type": "Bearer", "expires_in": tokens.expiresIn,
                    "refresh_token": tokens.refreshToken, "scope": tokens.scope,
                ]
                let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
                return HTTPAnswer(
                    status: 200, fields: Self.noStore + [HTTPField("Content-Type", "application/json")], body: data)
            }
        } catch {
            return Self.error(503, .temporarilyUnavailable, Self.message(error))
        }
    }

    // MARK: - Sessions are the MCP endpoint's

    public func keep(open: Set<RemoteSessionID>, detached: [RemoteDetachedSession], sequence: UInt64) async {
        await mcp.keep(open: open, detached: detached, sequence: sequence)
    }

    public func sweep() async {
        await mcp.sweep()
    }

    public func drain() async -> [RemoteDetachedSession] {
        await mcp.drain()
    }

    public func closeAll() async {
        await mcp.closeAll()
    }

    // MARK: - Answers

    static let noStore = [HTTPField("Cache-Control", "no-store"), HTTPField("Pragma", "no-cache")]

    static func document(_ data: Data) -> HTTPAnswer {
        HTTPAnswer(
            status: 200,
            fields: [HTTPField("Content-Type", "application/json"), HTTPField("Cache-Control", "max-age=300")],
            body: data)
    }

    static func error(_ status: Int, _ code: OAuthError.Code, _ reason: String) -> HTTPAnswer {
        error(status, OAuthError(code, reason))
    }

    // A client that sent Basic credentials and is refused as a client hears the scheme it tried (RFC 6749 section 5.2).
    static func error(_ status: Int, _ error: OAuthError, basic: Bool = false) -> HTTPAnswer {
        var fields = noStore + [HTTPField("Content-Type", "application/json")]
        if status == 401, basic {
            fields.append(HTTPField("WWW-Authenticate", #"Basic realm="OSMates""#))
        }
        return HTTPAnswer(status: status, fields: fields, body: error.json)
    }

    static func message(_ error: any Error) -> String {
        guard let error = error as? ServiceError else { return "This Mac didn't answer." }
        switch error {
        case .remoteUnavailable(let reason), .deviceNotAllowed(let reason): return reason
        default: return error.description
        }
    }
}
