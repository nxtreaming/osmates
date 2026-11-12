import CryptoKit
import Foundation

// MCP for cloud clients at this Mac's Funnel name, with OAuth on the Mac (ADR-0194). Tailscale's Funnel forwards raw
// TCP from port 8443 of the name to 127.0.0.1:7333, where osmates-remoted ends TLS under the certificate Tailscale
// issues for the name. The authorization endpoint is on the tailnet page, where the person's passkey signs in.
public enum CloudListener {
    // One of the three ports Funnel allows; 443 is the one a person's own `tailscale serve` takes by default.
    public static let funnelPort: UInt16 = 8443
    public static let host = "127.0.0.1"
    public static let port: UInt16 = 7333
    // The TCP forward's target as tailscaled keeps it in its serve config.
    public static var forward: String { "\(host):\(port)" }

    public static let mcpPath = "/mcp"
    public static let tokenPath = "/oauth/token"
    public static let registrationPath = "/oauth/register"
    // RFC 9728 section 3.1: the well-known string inserted before the resource's path.
    public static let resourceMetadataPath = "/.well-known/oauth-protected-resource" + mcpPath
    public static let rootResourceMetadataPath = "/.well-known/oauth-protected-resource"
    // RFC 8414 section 3.1, for an issuer without a path.
    public static let serverMetadataPath = "/.well-known/oauth-authorization-server"
    public static let authorizePath = "/oauth/authorize"
    public static let scope = "mcp"
    // A client may ask for it to say it wants a refresh token; every grant gets one.
    public static let offlineScope = "offline_access"

    public static let accessLifetime: TimeInterval = 60 * 60
    // A grant whose refresh token goes unused this long ends.
    public static let refreshLifetime: TimeInterval = 30 * 24 * 60 * 60
    public static let codeLifetime: TimeInterval = 2 * 60
    // A page's authorization request, from the client's redirect to the person's answer.
    public static let requestLifetime: Duration = .seconds(10 * 60)
    // How long osmatesd waits for the person's answer on the Mac.
    public static let consentWait: Duration = .seconds(5 * 60)

    public static let maximumClients = 64
    // A registration no grant uses goes after this.
    public static let unusedClientLifetime: TimeInterval = 24 * 60 * 60
    public static let maximumGrants = 32
    // The token and registration endpoints' bodies; an MCP request's is Local's.
    public static let maximumOAuthBody = 16 * 1024
    // Requests that carry no live access token reach the helper's checks at most this often a second.
    public static let unauthenticatedPerSecond = 10
    public static let registrationsPerMinute = 10
    // Access tokens the helper keeps checked, with their grant, until they expire.
    public static let checkedTokens = 256
    // Superseded refresh tokens a grant remembers, so that a replay ends it (OAuth 2.1 section 4.3.1).
    public static let supersededKept = 16
    public static let accessTokensKept = 4

    public static func origin(_ name: TailnetName) -> String { "https://\(name):\(funnelPort)" }
    public static func host(_ name: TailnetName) -> String { "\(name):\(funnelPort)" }
    // The canonical URI of the MCP server, which every token is bound to (RFC 8707 section 2).
    public static func resource(_ name: TailnetName) -> String { origin(name) + mcpPath }
    public static func issuer(_ name: TailnetName) -> String { origin(name) }
    public static func resourceMetadata(_ name: TailnetName) -> String { origin(name) + resourceMetadataPath }
    public static func authorizationEndpoint(_ name: TailnetName) -> String {
        TailnetListener.origin(name) + authorizePath
    }
    public static func tokenEndpoint(_ name: TailnetName) -> String { origin(name) + tokenPath }
    public static func registrationEndpoint(_ name: TailnetName) -> String { origin(name) + registrationPath }
}

// The funnel config OSMates added, which turning Cloud Clients off removes and nothing else.
public struct FunnelRecord: Codable, Hashable, Sendable {
    public var name: TailnetName
    public var port: UInt16
    public var forward: String

    public init(name: TailnetName, port: UInt16 = CloudListener.funnelPort, forward: String = CloudListener.forward) {
        self.name = name
        self.port = port
        self.forward = forward
    }
}

// Why Cloud Clients don't serve, as osmates-remoted found it.
public enum CloudProblem: Error, Codable, Hashable, Sendable {
    // The tailnet page doesn't serve, so there is no passkey sign-in to authorize a client.
    case tailnet(TailnetProblem)
    // The tailnet's policy doesn't give this Mac the `funnel` node attribute.
    case funnelOff
    // Port 8443 of the name serves something else, which OSMates leaves alone.
    case portInUse(String)
    // `tailscale funnel` failed, with what it said.
    case funnel(String)
    case cannotListen(String)

    public var reason: String {
        switch self {
        case .tailnet(let problem): problem.reason
        case .funnelOff: "the tailnet's policy doesn't allow Funnel for this Mac"
        case .portInUse(let what):
            "port \(CloudListener.funnelPort) of the Funnel name already serves \(what): turn that off first"
        case .funnel(let said): "Tailscale didn't add the funnel: \(said)"
        case .cannotListen(let said): "port \(CloudListener.port) on this Mac's loopback can't be used: \(said)"
        }
    }
}

public enum CloudState: Codable, Hashable, Sendable {
    case off
    case starting
    case serving(TailnetName)
    case failed(CloudProblem)

    public var name: TailnetName? {
        if case .serving(let name) = self { name } else { nil }
    }

    // What a cloud client's connector takes.
    public var url: String? { name.map(CloudListener.resource) }
}

// A grant, by its id: `grant-` and 12 lowercase hexadecimal digits.
public struct CloudGrantID: Hashable, Sendable, Codable, LosslessStringConvertible, Comparable {
    public let rawValue: String
    static let prefix = "grant-"

    public init() {
        rawValue = Self.prefix + UUID().uuidString.lowercased().filter(\.isHexDigit).prefix(12)
    }

    public init?(_ description: String) {
        guard description.hasPrefix(Self.prefix),
            description.dropFirst(Self.prefix.count).isASCIIHex(count: 12, allowingUppercase: false)
        else { return nil }
        rawValue = description
    }

    public var description: String { rawValue }

    public static func < (lhs: CloudGrantID, rhs: CloudGrantID) -> Bool { lhs.rawValue < rhs.rawValue }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let text = try container.decode(String.self)
        guard let id = CloudGrantID(text) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "\(text) is not a grant's id")
        }
        self = id
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

// A pending answer the Mac asks for, by its id: `cns-` and 12 lowercase hexadecimal digits.
public struct CloudConsentID: Hashable, Sendable, Codable, LosslessStringConvertible {
    public let rawValue: String
    static let prefix = "cns-"

    public init() {
        rawValue = Self.prefix + UUID().uuidString.lowercased().filter(\.isHexDigit).prefix(12)
    }

    public init?(_ description: String) {
        guard description.hasPrefix(Self.prefix),
            description.dropFirst(Self.prefix.count).isASCIIHex(count: 12, allowingUppercase: false)
        else { return nil }
        rawValue = description
    }

    public var description: String { rawValue }

    static let host = "cloud-client"

    // The link the app's notification opens: the id and nothing else, so it can't answer anything.
    public var url: URL {
        URL(string: "\(ApprovalID.scheme)://\(Self.host)/\(rawValue)") ?? URL(filePath: "/")
    }

    public init?(url: URL) {
        guard url.scheme == ApprovalID.scheme, url.host() == Self.host, url.user() == nil, url.port == nil,
            url.query() == nil, url.fragment() == nil
        else { return nil }
        let path = url.path(percentEncoded: true)
        guard path.hasPrefix("/"), let id = CloudConsentID(String(path.dropFirst())) else { return nil }
        self = id
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let text = try container.decode(String.self)
        guard let id = CloudConsentID(text) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "\(text) is not a consent's id")
        }
        self = id
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

// What the person sees of a client: the name it gave, which nothing checks, the host its codes go to, and for a client
// ID metadata document the host that served it.
public struct CloudClientFacts: Codable, Hashable, Sendable {
    public var clientID: String
    public var name: String
    public var redirectHost: String
    public var documentHost: String?
    // Every redirect URI is this Mac's or another computer's loopback, which any program there can take.
    public var localhostOnly: Bool

    public init(clientID: String, name: String, redirectHost: String, documentHost: String?, localhostOnly: Bool) {
        self.clientID = clientID
        self.name = GuestText.printable(name)
        self.redirectHost = redirectHost
        self.documentHost = documentHost
        self.localhostOnly = localhostOnly
    }

    // `Claude (claude.ai)`: the name as given, then the host that takes its codes.
    public var shownName: String {
        name == redirectHost ? name : "\(name) (\(redirectHost))"
    }
}

// A client the person allowed, as Settings > Remote and `osmates remote clients` list it; its secrets never are.
public struct CloudGrant: Codable, Hashable, Sendable, Identifiable {
    public var id: CloudGrantID
    public var client: CloudClientFacts
    public var profile: AgentProfile
    // The passkey that signed in on the tailnet page when the person allowed it.
    public var approvedWith: String
    public var createdAt: Date
    public var lastUsedAt: Date?
    // Its refresh token's: a grant whose client doesn't come back by then ends.
    public var expiresAt: Date

    public init(
        id: CloudGrantID = CloudGrantID(), client: CloudClientFacts, profile: AgentProfile, approvedWith: String,
        createdAt: Date, lastUsedAt: Date? = nil, expiresAt: Date
    ) {
        self.id = id
        self.client = client
        self.profile = profile
        self.approvedWith = approvedWith
        self.createdAt = Self.seconds(createdAt)
        self.lastUsedAt = lastUsedAt.map(Self.seconds)
        self.expiresAt = Self.seconds(expiresAt)
    }

    public static func seconds(_ date: Date) -> Date {
        Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down))
    }

    // The trail and the questions name it as the client's name and host; its sessions are its own (ADR-0194).
    public var agentClient: AgentClient {
        AgentClient(key: AgentClient.remoteKeyPrefix + id.rawValue, kind: .remote, name: client.shownName)
    }
}

// An access token osmatesd issued: its digest and expiry.
public struct CloudAccessToken: Codable, Hashable, Sendable {
    public var digest: RemoteTokenDigest
    public var expiresAt: Date

    public init(digest: RemoteTokenDigest, expiresAt: Date) {
        self.digest = digest
        self.expiresAt = CloudGrant.seconds(expiresAt)
    }
}

// What osmatesd keeps of a grant: the listing, the resource its tokens are bound to and the digests of its tokens.
public struct CloudGrantRecord: Codable, Hashable, Sendable {
    public var grant: CloudGrant
    public var resource: String
    public var scope: String
    public var refresh: RemoteTokenDigest
    public var superseded: [RemoteTokenDigest]
    public var access: [CloudAccessToken]

    public init(
        grant: CloudGrant, resource: String, scope: String, refresh: RemoteTokenDigest,
        superseded: [RemoteTokenDigest] = [], access: [CloudAccessToken] = []
    ) {
        self.grant = grant
        self.resource = resource
        self.scope = scope
        self.refresh = refresh
        self.superseded = superseded
        self.access = access
    }
}

// How a client authenticates at the token endpoint (RFC 7591 section 2).
public enum CloudClientAuthMethod: String, Codable, Hashable, Sendable, CaseIterable {
    case none
    case secretPost = "client_secret_post"
    case secretBasic = "client_secret_basic"
}

// A client registered through RFC 7591: its id is 128 random bits, its secret only a digest.
public struct CloudClientRecord: Codable, Hashable, Sendable {
    public static let prefix = "osmc-"

    public var id: String
    public var name: String
    public var redirectURIs: [String]
    public var authMethod: CloudClientAuthMethod
    public var secret: RemoteTokenDigest?
    public var registeredAt: Date

    public init(
        id: String = CloudClientRecord.makeID(), name: String, redirectURIs: [String],
        authMethod: CloudClientAuthMethod, secret: RemoteTokenDigest?, registeredAt: Date
    ) {
        self.id = id
        self.name = name
        self.redirectURIs = redirectURIs
        self.authMethod = authMethod
        self.secret = secret
        self.registeredAt = CloudGrant.seconds(registeredAt)
    }

    public static func makeID() -> String {
        prefix + SymmetricKey(size: .bits128).withUnsafeBytes { $0.map { String(format: "%02x", $0) }.joined() }
    }

    public static func isID(_ text: String) -> Bool {
        text.hasPrefix(prefix) && text.dropFirst(prefix.count).isASCIIHex(count: 32, allowingUppercase: false)
    }
}

// cloud.json under Application Support/OSMates/Remote, which osmatesd alone writes.
public struct CloudClientBook: Codable, Hashable, Sendable {
    public var clients: [CloudClientRecord]
    public var grants: [CloudGrantRecord]
    public var funnel: FunnelRecord?

    public init(clients: [CloudClientRecord] = [], grants: [CloudGrantRecord] = [], funnel: FunnelRecord? = nil) {
        self.clients = clients
        self.grants = grants
        self.funnel = funnel
    }

    public func client(_ id: String) -> CloudClientRecord? {
        clients.first { $0.id == id }
    }

    public func grant(holding token: RemoteTokenDigest, at now: Date) -> (CloudGrantRecord, CloudAccessToken)? {
        for record in grants {
            if let access = record.access.first(where: { $0.digest.matches(token) }), access.expiresAt > now {
                return (record, access)
            }
        }
        return nil
    }

    // Registrations past the limit go oldest first, those a grant uses never; false when every one is in use.
    public mutating func admit(_ client: CloudClientRecord, at now: Date) -> Bool {
        let used = Set(grants.map(\.grant.client.clientID))
        clients.removeAll {
            !used.contains($0.id) && now.timeIntervalSince($0.registeredAt) >= CloudListener.unusedClientLifetime
        }
        while clients.count >= CloudListener.maximumClients {
            guard
                let oldest = clients.indices.filter({ !used.contains(clients[$0].id) }).min(by: {
                    clients[$0].registeredAt < clients[$1].registeredAt
                })
            else { return false }
            clients.remove(at: oldest)
        }
        clients.append(client)
        return true
    }

    // Grants whose refresh token went unused past its lifetime end; their access tokens went before.
    public mutating func sweep(at now: Date) -> [CloudGrantID] {
        let ended = grants.filter { $0.grant.expiresAt <= now }.map(\.grant.id)
        grants.removeAll { $0.grant.expiresAt <= now }
        for index in grants.indices {
            grants[index].access.removeAll { $0.expiresAt <= now }
        }
        return ended
    }
}

// A client's request the tailnet page took after the person's passkey, which the Mac shows before anything is issued.
public struct CloudConsentRequest: Codable, Hashable, Sendable {
    public var client: CloudClientFacts
    public var redirectURI: String
    // The request named it, so the token request must name it too (OAuth 2.1 section 4.1.3).
    public var redirectGiven: Bool
    public var challenge: String
    public var resource: String
    public var scope: String
    public var profile: AgentProfile
    public var passkey: RemoteDeviceID

    public init(
        client: CloudClientFacts, redirectURI: String, redirectGiven: Bool = true, challenge: String,
        resource: String, scope: String, profile: AgentProfile, passkey: RemoteDeviceID
    ) {
        self.client = client
        self.redirectURI = redirectURI
        self.redirectGiven = redirectGiven
        self.challenge = challenge
        self.resource = resource
        self.scope = scope
        self.profile = profile
        self.passkey = passkey
    }
}

// What the app shows on the Mac: the client, where its codes go, the profile it gets and who asked.
public struct CloudConsent: Codable, Hashable, Sendable, Identifiable {
    public var id: CloudConsentID
    public var client: CloudClientFacts
    public var profile: AgentProfile
    public var passkey: String
    public var requestedAt: Date
    public var expiresAt: Date

    public init(
        id: CloudConsentID = CloudConsentID(), client: CloudClientFacts, profile: AgentProfile, passkey: String,
        requestedAt: Date, expiresAt: Date
    ) {
        self.id = id
        self.client = client
        self.profile = profile
        self.passkey = passkey
        self.requestedAt = CloudGrant.seconds(requestedAt)
        self.expiresAt = CloudGrant.seconds(expiresAt)
    }
}

// The answers the app waits for, after a sequence.
public struct CloudConsents: Codable, Hashable, Sendable {
    public var sequence: UInt64
    public var pending: [CloudConsent]

    public init(sequence: UInt64 = 0, pending: [CloudConsent] = []) {
        self.sequence = sequence
        self.pending = pending
    }
}

// An authorization code osmatesd issued once the Mac allowed it; it keeps only its digest.
public struct CloudCode: Hashable, Sendable {
    public var digest: RemoteTokenDigest
    public var request: CloudConsentRequest
    public var approvedWith: String
    public var expiresAt: Date

    public init(digest: RemoteTokenDigest, request: CloudConsentRequest, approvedWith: String, expiresAt: Date) {
        self.digest = digest
        self.request = request
        self.approvedWith = approvedWith
        self.expiresAt = expiresAt
    }
}

// A token request as the helper parsed it; osmatesd checks the client, the code or refresh token and PKCE.
public struct CloudTokenRequest: Codable, Hashable, Sendable {
    public enum Grant: Codable, Hashable, Sendable {
        case code(code: String, verifier: String, redirectURI: String?)
        case refresh(token: String, scope: String?)
    }

    public var clientID: String
    public var secret: String?
    // How the client sent its secret: a Basic header or the body.
    public var authMethod: CloudClientAuthMethod
    public var resource: String?
    public var grant: Grant

    public init(
        clientID: String, secret: String? = nil, authMethod: CloudClientAuthMethod = .none, resource: String? = nil,
        grant: Grant
    ) {
        self.clientID = clientID
        self.secret = secret
        self.authMethod = authMethod
        self.resource = resource
        self.grant = grant
    }
}

// The token endpoint's answer: tokens, or an OAuth error the helper writes as RFC 6749 section 5.2 has it.
public enum CloudTokenOutcome: Codable, Hashable, Sendable {
    case issued(CloudTokens)
    case refused(OAuthError)
}

public struct CloudTokens: Codable, Hashable, Sendable {
    public var accessToken: String
    public var refreshToken: String
    public var expiresIn: Int
    public var scope: String

    public init(accessToken: String, refreshToken: String, expiresIn: Int, scope: String) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresIn = expiresIn
        self.scope = scope
    }
}

// What a checked access token stands for, which the helper keeps until it expires.
public struct CloudAccess: Codable, Hashable, Sendable {
    public var grant: CloudGrantID
    public var expiresAt: Date

    public init(grant: CloudGrantID, expiresAt: Date) {
        self.grant = grant
        self.expiresAt = expiresAt
    }
}

// The registration the helper checked, for osmatesd to keep; the answer carries the secret this once.
public struct CloudRegistration: Codable, Hashable, Sendable {
    public var name: String
    public var redirectURIs: [String]
    public var authMethod: CloudClientAuthMethod

    public init(name: String, redirectURIs: [String], authMethod: CloudClientAuthMethod) {
        self.name = name
        self.redirectURIs = redirectURIs
        self.authMethod = authMethod
    }
}

public struct CloudRegistered: Codable, Hashable, Sendable {
    public var client: CloudClientRecord
    public var secret: String?

    public init(client: CloudClientRecord, secret: String?) {
        self.client = client
        self.secret = secret
    }
}

// What osmates-remoted follows of Cloud Clients in osmatesd's state.
public struct CloudHelperState: Codable, Hashable, Sendable {
    // The funnel config OSMates added, which the helper removes once Cloud Clients is off.
    public var funnel: FunnelRecord?
    // Grants that may still hold access tokens: the helper forgets the tokens of any other.
    public var grants: Set<CloudGrantID>

    public init(funnel: FunnelRecord? = nil, grants: Set<CloudGrantID> = []) {
        self.funnel = funnel
        self.grants = grants
    }
}
