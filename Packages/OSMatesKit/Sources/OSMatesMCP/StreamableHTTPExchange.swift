import Foundation
import OSMatesApplication
import OSMatesDomain

extension HTTPAnswer {
    public static func json(_ status: Int, _ message: JSONValue, fields: [HTTPField] = []) -> HTTPAnswer {
        HTTPAnswer(
            status: status, fields: [HTTPField("Content-Type", "application/json")] + fields,
            body: StdioTransport.encoded(message) ?? Data())
    }

    // A JSON-RPC error, without an id when the request had none that could be read.
    public static func error(
        _ status: Int, _ code: Int, _ message: String, id: JSONValue? = nil, data: JSONValue? = nil
    ) -> HTTPAnswer {
        .json(status, JSONRPCMessage.error(JSONRPCError(code: code, message: message, data: data), id: id))
    }
}

// A listener's rules for who may reach its MCP endpoint (ADR-0150 point 4).
public struct MCPEndpointRules: Hashable, Sendable {
    // The bearer tokens a listener takes.
    public enum Credentials: Hashable, Sendable {
        // `osm_` tokens the person made (ADR-0150 point 7).
        case tokens
        // A cloud client's `osa_` access tokens at this Funnel name, refused with RFC 9728's challenge (ADR-0194).
        case cloud(TailnetName)
    }

    public var path: String
    // Host values it answers to; any other is a name rebound to this Mac, answered 421.
    public var hosts: Set<String>
    // An Origin outside these is 403; a request without one, as clients that are not browsers send, passes.
    public var origins: Set<String>
    public var credentials: Credentials

    public init(path: String, hosts: Set<String>, origins: Set<String>, credentials: Credentials = .tokens) {
        self.path = path
        self.hosts = hosts
        self.origins = origins
        self.credentials = credentials
    }

    public static let local = MCPEndpointRules(
        path: LocalListener.path, hosts: LocalListener.hosts, origins: LocalListener.origins)

    public static func cloud(_ name: TailnetName) -> MCPEndpointRules {
        MCPEndpointRules(
            path: CloudListener.mcpPath, hosts: [CloudListener.host(name)], origins: [CloudListener.origin(name)],
            credentials: .cloud(name))
    }

    // The bearer's secret in the form these credentials take.
    public func bearer(_ head: HTTPHead) -> RemoteTokenSecret? {
        switch credentials {
        case .tokens: StreamableHTTPExchange.bearer(head)
        case .cloud: StreamableHTTPExchange.bearer(head, prefix: CloudSecret.access)
        }
    }

    // 401, with where a cloud client finds the authorization server (RFC 9728 section 5.1); `refused` says a token was
    // sent and isn't taken.
    public func unauthorized(refused: Bool) -> HTTPAnswer {
        switch credentials {
        case .tokens: StreamableHTTPExchange.unauthorized
        case .cloud(let name):
            HTTPAnswer(
                status: 401,
                fields: [HTTPField("WWW-Authenticate", OAuthMetadata.challenge(name, refusedToken: refused))])
        }
    }
}

// MCP's Streamable HTTP transport without sockets, both eras (ADR-0150 point 5).
public enum StreamableHTTPExchange {
    public static let versionField = "MCP-Protocol-Version"
    public static let methodField = "Mcp-Method"
    public static let nameField = "Mcp-Name"
    public static let sessionField = "Mcp-Session-Id"
    // MCP 2026-07-28: the headers do not match the body, or a required one is missing or malformed.
    public static let headerMismatch = -32020
    // A request without the version header speaks the first revision that had this transport.
    public static let assumedLegacyVersion = "2025-03-26"
    // 2024-11-05's HTTP transport was HTTP+SSE, which this endpoint does not serve.
    public static let httpLegacyVersions = MCPServer.legacyVersions.filter { $0 != "2024-11-05" }
    static let base64Prefix = "=?base64?"
    static let base64Suffix = "?="

    // MARK: - Before the body

    // Host, path, Origin and method, before anything else is read; nil lets the request on.
    public static func screen(_ head: HTTPHead, rules: MCPEndpointRules) -> HTTPAnswer? {
        let hosts = head.values("Host")
        guard hosts.count == 1, let host = hosts.first, rules.hosts.contains(host.lowercased()) else {
            return HTTPAnswer(status: 421)
        }
        guard head.path == rules.path else {
            return HTTPAnswer(status: 404)
        }
        let origins = head.values("Origin")
        guard origins.count <= 1, origins.allSatisfy({ rules.origins.contains($0.lowercased()) }) else {
            return .error(403, JSONRPCError.invalidRequest, "This endpoint takes no requests from that origin.")
        }
        guard ["POST", "GET", "DELETE"].contains(head.method) else {
            return HTTPAnswer(status: 405, fields: [HTTPField("Allow", "POST, GET, DELETE")])
        }
        return nil
    }

    // The bearer token's secret, or nil when the request carries none in the form tokens have.
    public static func bearer(_ head: HTTPHead, prefix: String = RemoteTokenSecret.prefix) -> RemoteTokenSecret? {
        let values = head.values("Authorization")
        guard values.count == 1, let value = values.first else { return nil }
        let parts = value.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        guard parts.count == 2, parts[0].caseInsensitiveCompare("Bearer") == .orderedSame else { return nil }
        return RemoteTokenSecret(String(parts[1]).trimmingCharacters(in: .whitespaces), prefix: prefix)
    }

    public static let unauthorized = HTTPAnswer(
        status: 401, fields: [HTTPField("WWW-Authenticate", #"Bearer realm="OSMates""#)])

    // MARK: - A POST

    // What a POST carries once its headers matched its body.
    public struct Post: Sendable {
        public enum Kind: Sendable, Equatable {
            case request(id: JSONValue, method: String)
            case notification(method: String)
            // A client's answer, which an older client may send and this server never asks for.
            case response
        }

        public var era: RemoteEra
        public var version: String
        public var kind: Kind
        // An older client's session, when it sent one.
        public var session: String?
        // The client takes the answer as an SSE stream, as JSON, or both.
        public var acceptsStream: Bool
        public var acceptsJSON: Bool
        public var message: JSONValue
    }

    public static func post(_ head: HTTPHead, body: Data) -> Result<Post, HTTPAnswer> {
        let accepts = accepted(head)
        guard accepts.json || accepts.stream else {
            return .failure(HTTPAnswer(status: 406))
        }
        guard let type = head.value("Content-Type"),
            type.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased() == "application/json"
        else {
            return .failure(HTTPAnswer(status: 415))
        }
        let parsed: JSONRPCMessage
        do {
            parsed = try JSONRPCMessage(parsing: body)
        } catch {
            return .failure(.error(400, error.code, error.message))
        }
        guard let message = try? JSONDecoder().decode(JSONValue.self, from: body) else {
            return .failure(.error(400, JSONRPCError.parseError, "The message is not valid JSON."))
        }
        let kind: Post.Kind =
            switch (parsed.id, parsed.method) {
            case (let id?, let method?): .request(id: id, method: method)
            case (nil, let method?): .notification(method: method)
            default: .response
            }
        let id = parsed.id
        let sessions = head.values(sessionField)
        guard sessions.count <= 1 else {
            return .failure(.error(400, JSONRPCError.invalidRequest, "A request carries one \(sessionField).", id: id))
        }
        let versions = head.values(versionField)
        guard versions.count <= 1 else {
            return .failure(.error(400, headerMismatch, "Header mismatch: more than one \(versionField).", id: id))
        }
        let bodyVersion = parsed.params?["_meta"]?[MCPServer.protocolVersionKey]?.stringValue
        guard let version = versions.first else {
            // Revisions before 2025-06-18 sent no version header; a 2026-07-28 body must have it.
            if let bodyVersion {
                return .failure(
                    .error(
                        400, headerMismatch, "Header mismatch: \(versionField) is missing for \(bodyVersion).", id: id))
            }
            return .success(
                Post(
                    era: .legacy, version: assumedLegacyVersion, kind: kind, session: sessions.first,
                    acceptsStream: accepts.stream, acceptsJSON: accepts.json, message: message))
        }
        if MCPServer.modernVersions.contains(version) {
            if let mismatch = mismatch(head, parsed, version: version) {
                return .failure(.error(400, headerMismatch, "Header mismatch: \(mismatch)", id: id))
            }
            if kind == .response {
                return .failure(.error(400, JSONRPCError.invalidRequest, "Clients send no responses.", id: id))
            }
            return .success(
                Post(
                    era: .modern, version: version, kind: kind, session: nil, acceptsStream: accepts.stream,
                    acceptsJSON: accepts.json, message: message))
        }
        guard httpLegacyVersions.contains(version) else {
            return .failure(unsupported(version, id: id))
        }
        if let bodyVersion, bodyVersion != version {
            return .failure(
                .error(
                    400, headerMismatch,
                    "Header mismatch: \(versionField) \(version) does not match the body's \(bodyVersion).", id: id))
        }
        return .success(
            Post(
                era: .legacy, version: version, kind: kind, session: sessions.first, acceptsStream: accepts.stream,
                acceptsJSON: accepts.json, message: message))
    }

    // An unknown or unserved version, with the versions this endpoint speaks.
    static func unsupported(_ version: String, id: JSONValue?) -> HTTPAnswer {
        .error(
            400, JSONRPCError.unsupportedProtocolVersion, "Unsupported protocol version", id: id,
            data: [
                "supported": .array((MCPServer.modernVersions + httpLegacyVersions).map(JSONValue.string)),
                "requested": .string(version),
            ])
    }

    // The body member each method's Mcp-Name carries: the core's, then the tasks extension's.
    static let named: [(method: String, member: String)] = [
        ("tools/call", "name"), ("resources/read", "uri"), ("prompts/get", "name"), ("tasks/get", "taskId"),
        ("tasks/update", "taskId"), ("tasks/cancel", "taskId"),
    ]

    // The 2026-07-28 headers against the body; nil when they agree.
    static func mismatch(_ head: HTTPHead, _ message: JSONRPCMessage, version: String) -> String? {
        guard message.params?["_meta"]?[MCPServer.protocolVersionKey]?.stringValue == version else {
            return "\(versionField) \(version) does not match the body's protocol version."
        }
        guard let method = message.method else { return nil }
        let methods = head.values(methodField)
        guard methods.count == 1, methods.first == method else {
            return "\(methodField) is missing or does not match the body's method."
        }
        let names = head.values(nameField)
        guard let key = named.first(where: { $0.method == method })?.member else {
            return names.isEmpty
                ? nil : "\(nameField) is sent only with \(named.map { $0.method }.joined(separator: ", "))."
        }
        guard names.count == 1, let header = names.first, let value = decodedName(header) else {
            return "\(nameField) is missing or malformed."
        }
        guard value == message.params?[key]?.stringValue else {
            return "\(nameField) does not match the body's \(key)."
        }
        return nil
    }

    // A plain value of visible ASCII and spaces, or `=?base64?...?=` of its UTF-8; nil for anything else.
    public static func decodedName(_ header: String) -> String? {
        guard header.utf8.allSatisfy({ (0x20...0x7E).contains($0) || $0 == 0x09 }) else { return nil }
        guard header.hasPrefix(base64Prefix), header.hasSuffix(base64Suffix),
            header.utf8.count >= base64Prefix.utf8.count + base64Suffix.utf8.count
        else { return header }
        let encoded = header.dropFirst(base64Prefix.count).dropLast(base64Suffix.count)
        guard let data = Data(base64Encoded: String(encoded)) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    // A request without Accept takes either; a quality of 0, as RFC 9110 writes it, refuses a type.
    static func accepted(_ head: HTTPHead) -> (json: Bool, stream: Bool) {
        let values = head.values("Accept")
        guard !values.isEmpty else { return (true, true) }
        var types: Set<String> = []
        for range in values.flatMap({ $0.split(separator: ",") }) {
            let parts = range.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            guard let type = parts.first, !type.isEmpty else { continue }
            let refused = parts.dropFirst().contains { parameter in
                let pair = parameter.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                return pair.count == 2 && pair[0] == "q" && pair[1].wholeMatch(of: /0(\.0{0,3})?/) != nil
            }
            if !refused {
                types.insert(type)
            }
        }
        let any = types.contains("*/*")
        return (
            any || types.contains("application/json") || types.contains("application/*"),
            any || types.contains("text/event-stream") || types.contains("text/*")
        )
    }

    // MARK: - Answers

    // Whether a message ends its request's exchange: the response to it.
    public static func isFinal(_ message: JSONValue, of id: JSONValue) -> Bool {
        message["method"] == nil && message["id"] == id
    }

    // 404 for an unknown 2026-07-28 method, told apart from a missing endpoint by its JSON-RPC error.
    public static func status(of response: JSONValue, era: RemoteEra) -> Int {
        era == .modern && response["error"]?["code"]?.intValue == JSONRPCError.methodNotFound ? 404 : 200
    }

    public static let streamFields = [
        HTTPField("Content-Type", "text/event-stream"), HTTPField("Cache-Control", "no-cache"),
        HTTPField("X-Accel-Buffering", "no"),
    ]

    // One SSE event of one message.
    public static func event(_ message: JSONValue) -> Data {
        Data("event: message\ndata: ".utf8) + (StdioTransport.encoded(message) ?? Data()) + Data("\n\n".utf8)
    }

    // A comment line, which keeps a quiet stream open past intermediaries' and clients' idle limits.
    public static let keepAlive = Data(":\n\n".utf8)

    // An older client's GET and DELETE need its session; otherwise 405, as for 2026-07-28 clients.
    public static func sessionRequest(_ head: HTTPHead) -> Result<String, HTTPAnswer> {
        let notAllowed = HTTPAnswer(status: 405, fields: [HTTPField("Allow", "POST")])
        let sessions = head.values(sessionField)
        guard sessions.count == 1, let session = sessions.first else {
            return .failure(notAllowed)
        }
        let versions = head.values(versionField)
        guard versions.count <= 1 else {
            return .failure(.error(400, headerMismatch, "Header mismatch: more than one \(versionField)."))
        }
        if let version = versions.first {
            if MCPServer.modernVersions.contains(version) {
                return .failure(notAllowed)
            }
            guard httpLegacyVersions.contains(version) else {
                return .failure(unsupported(version, id: nil))
            }
        }
        if head.method == "GET", !accepted(head).stream {
            return .failure(HTTPAnswer(status: 406))
        }
        return .success(session)
    }

    // An Mcp-Session-Id: 128 random bits in lowercase hexadecimal, which no client can guess.
    public static func newSessionID() -> String {
        RemoteSessionID().rawValue
    }

    public static let unknownSession = HTTPAnswer.error(
        404, JSONRPCError.invalidRequest, "The session ended; initialize again.")
    public static let sessionNeeded = HTTPAnswer.error(
        400, JSONRPCError.invalidRequest, "This request needs the \(sessionField) its initialize gave.")
}
