import CryptoKit
import Foundation

// What Remote serves; everything is off until the person turns it on (ADR-0150, ADR-0151).
public struct RemoteSettings: Codable, Hashable, Sendable {
    // MCP over HTTP on port 7330 of 127.0.0.1 and ::1.
    public var local: Bool
    // This Network: the Device listener on port 7331 of every interface, for the person's paired Macs.
    public var network: Bool
    // The browser at this Mac's tailnet name, on port 7332 of its tailnet addresses, with passkeys (ADR-0174).
    public var tailnet: Bool
    // MCP for cloud clients at the Funnel name, with OAuth on this Mac; only with the tailnet page (ADR-0194).
    public var cloudClients: Bool

    public init(local: Bool = false, network: Bool = false, tailnet: Bool = false, cloudClients: Bool = false) {
        self.local = local
        self.network = network
        self.tailnet = tailnet
        self.cloudClients = cloudClients
    }

    public var servesAnything: Bool { local || network || tailnet || cloudClients }
}

// nil leaves a switch as osmatesd has it, so a client's stale view never turns back another's change (ADR-0150).
public struct RemoteSettingsChange: Codable, Hashable, Sendable {
    public var local: Bool?
    public var network: Bool?
    public var tailnet: Bool?
    public var cloudClients: Bool?

    public init(local: Bool? = nil, network: Bool? = nil, tailnet: Bool? = nil, cloudClients: Bool? = nil) {
        self.local = local
        self.network = network
        self.tailnet = tailnet
        self.cloudClients = cloudClients
    }

    // Cloud Clients authorize on the tailnet page, so the page going off takes them with it (ADR-0194).
    public func applied(to settings: RemoteSettings) -> RemoteSettings {
        let tailnet = tailnet ?? settings.tailnet
        return RemoteSettings(
            local: local ?? settings.local, network: network ?? settings.network, tailnet: tailnet,
            cloudClients: tailnet && (cloudClients ?? settings.cloudClients))
    }
}

// The Local listener: plain HTTP on both loopback addresses, which no guest reaches (ADR-0150 point 4, ADR-0153).
public enum LocalListener {
    public static let host = "127.0.0.1"
    // Beside `host` when it binds: clients such as Node's try localhost at ::1 first.
    public static let ipv6Host = "::1"
    public static let port: UInt16 = 7330
    public static let path = "/mcp"
    // The Host headers and Origins it takes; anything else could be a page that rebound a name to loopback.
    public static let hosts: Set<String> = ["127.0.0.1:7330", "[::1]:7330", "localhost:7330"]
    public static let origins: Set<String> = ["http://127.0.0.1:7330", "http://[::1]:7330", "http://localhost:7330"]

    public static var url: String { "http://\(host):\(port)\(path)" }
}

// A token the person made, by its id: `tok-` and 12 lowercase hexadecimal digits.
public struct RemoteTokenID: Hashable, Sendable, Codable, LosslessStringConvertible, Comparable {
    public let rawValue: String

    public init() {
        rawValue = "tok-" + UUID().uuidString.lowercased().filter(\.isHexDigit).prefix(12)
    }

    public init?(_ description: String) {
        guard description.hasPrefix("tok-"), description.dropFirst(4).isASCIIHex(count: 12, allowingUppercase: false)
        else { return nil }
        rawValue = description
    }

    public var description: String { rawValue }

    public static func < (lhs: RemoteTokenID, rhs: RemoteTokenID) -> Bool { lhs.rawValue < rhs.rawValue }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let text = try container.decode(String.self)
        guard let id = RemoteTokenID(text) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "\(text) is not a token id")
        }
        self = id
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

// `osm_` and 52 lowercase base32 characters, 256 random bits; osmatesd keeps only its SHA-256.
public struct RemoteTokenSecret: Hashable, Sendable, CustomStringConvertible {
    public static let prefix = "osm_"
    static let alphabet = Array("abcdefghijklmnopqrstuvwxyz234567")
    static let length = 52

    public let text: String

    public init?(_ text: String) {
        self.init(text, prefix: Self.prefix)
    }

    // The same form under another prefix: Cloud Clients' codes, tokens and client secrets (ADR-0194).
    public init?(_ text: String, prefix: String) {
        let body = text.utf8.dropFirst(prefix.utf8.count)
        guard text.hasPrefix(prefix), body.count == Self.length,
            body.allSatisfy({ (0x61...0x7A).contains($0) || (0x32...0x37).contains($0) })
        else { return nil }
        self.text = text
    }

    public static func make(prefix: String = RemoteTokenSecret.prefix) -> RemoteTokenSecret {
        var generator = SystemRandomNumberGenerator()
        return make(prefix: prefix, using: &generator)
    }

    public static func make(using generator: inout some RandomNumberGenerator) -> RemoteTokenSecret {
        make(prefix: prefix, using: &generator)
    }

    // The bytes' bits five at a time; 256 bits fill 51 characters and a 52nd with one bit and zeros.
    public static func make(prefix: String, using generator: inout some RandomNumberGenerator) -> RemoteTokenSecret {
        let bytes = (0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
        var characters: [Character] = []
        var buffer = 0
        var bits = 0
        for byte in bytes {
            buffer = (buffer << 8) | Int(byte)
            bits += 8
            while bits >= 5 {
                characters.append(alphabet[(buffer >> (bits - 5)) & 31])
                bits -= 5
            }
        }
        if bits > 0 {
            characters.append(alphabet[(buffer << (5 - bits)) & 31])
        }
        return RemoteTokenSecret(unchecked: prefix + String(characters))
    }

    private init(unchecked text: String) {
        self.text = text
    }

    public var digest: RemoteTokenDigest { RemoteTokenDigest(of: text) }

    // Never the secret itself, so that a log or a description cannot carry it.
    public var description: String { String(text.prefix { $0 != "_" }) + "_…" }
}

// The SHA-256 of a token's secret, in lowercase hexadecimal: all osmatesd keeps of it.
public struct RemoteTokenDigest: Hashable, Sendable, Codable {
    public let hex: String

    public init(of secret: String) {
        hex = SHA256.hash(data: Data(secret.utf8)).hexText
    }

    public init?(hex: String) {
        guard hex.isASCIIHex(count: 64, allowingUppercase: false) else { return nil }
        self.hex = hex
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let text = try container.decode(String.self)
        guard let digest = RemoteTokenDigest(hex: text) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "not a SHA-256 in hexadecimal")
        }
        self = digest
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(hex)
    }

    // Both are digests of secrets, so a time that differs by where they differ tells nothing of a secret.
    public func matches(_ other: RemoteTokenDigest) -> Bool {
        let left = Array(hex.utf8)
        let right = Array(other.hex.utf8)
        guard left.count == right.count else { return false }
        return zip(left, right).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
}

// A token as the person sees it; its secret is never listed.
public struct RemoteToken: Codable, Hashable, Sendable, Identifiable {
    public static let nameLength = 1...64
    public static let days = 1...365

    public var id: RemoteTokenID
    public var name: String
    // The tools its sessions list and what osmatesd holds them to, as `osmates mcp --profile`.
    public var profile: AgentProfile
    public var createdAt: Date
    // Nil lasts until revoked.
    public var expiresAt: Date?
    public var lastUsedAt: Date?

    public init(
        id: RemoteTokenID = RemoteTokenID(), name: String, profile: AgentProfile, createdAt: Date,
        expiresAt: Date? = nil, lastUsedAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.profile = profile
        self.createdAt = Date(timeIntervalSince1970: createdAt.timeIntervalSince1970.rounded(.down))
        self.expiresAt = expiresAt.map { Date(timeIntervalSince1970: $0.timeIntervalSince1970.rounded(.down)) }
        self.lastUsedAt = lastUsedAt.map { Date(timeIntervalSince1970: $0.timeIntervalSince1970.rounded(.down)) }
    }

    public func hasExpired(at now: Date) -> Bool {
        expiresAt.map { now >= $0 } ?? false
    }

    // The person's name for the token, escaped, never what the client reports (ADR-0150 point 8).
    public var client: AgentClient {
        AgentClient(key: AgentClient.remoteKeyPrefix + id.rawValue, kind: .remote, name: GuestText.printable(name))
    }
}

// What the person asks for; checked before anything is made.
public struct RemoteTokenRequest: Codable, Hashable, Sendable {
    public var name: String
    public var profile: AgentProfile
    public var days: Int?

    public init(name: String, profile: AgentProfile = .operator, days: Int? = nil) {
        self.name = name
        self.profile = profile
        self.days = days
    }

    public func check(against tokens: [RemoteToken]) throws(RemoteTokenProblem) {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard RemoteToken.nameLength.contains(name.count), trimmed == name,
            !name.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
        else { throw .badName }
        guard !tokens.contains(where: { $0.name == name }) else { throw .nameTaken(name) }
        if let days, !RemoteToken.days.contains(days) { throw .badDays(days) }
    }
}

public enum RemoteTokenProblem: Error, Hashable, Sendable, CustomStringConvertible {
    case badName
    case nameTaken(String)
    case badDays(Int)
    case noSuchToken(String)

    public var description: String {
        switch self {
        case .badName:
            "A token's name is 1 to \(RemoteToken.nameLength.upperBound) characters, without control characters or "
                + "spaces at either end."
        case .nameTaken(let name): "There is already a token named \(GuestText.quoted(name))."
        case .badDays(let days):
            "A token lasts \(RemoteToken.days.lowerBound) to \(RemoteToken.days.upperBound) days, not \(days)."
        case .noSuchToken(let name): "There is no token \(GuestText.quoted(name))."
        }
    }
}

// What osmatesd keeps of a token: the listing and the digest of its secret.
public struct RemoteTokenRecord: Codable, Hashable, Sendable {
    public var token: RemoteToken
    public var digest: RemoteTokenDigest

    public init(token: RemoteToken, digest: RemoteTokenDigest) {
        self.token = token
        self.digest = digest
    }
}

// tokens.json under Application Support/OSMates/Remote, which osmatesd alone writes.
public struct RemoteTokenBook: Codable, Hashable, Sendable {
    public var tokens: [RemoteTokenRecord]

    public init(tokens: [RemoteTokenRecord] = []) {
        self.tokens = tokens
    }

    public func record(matching digest: RemoteTokenDigest) -> RemoteTokenRecord? {
        tokens.first { $0.digest.matches(digest) }
    }

    // By id or by name.
    public func index(of name: String) -> Int? {
        tokens.firstIndex { $0.token.id.rawValue == name } ?? tokens.firstIndex { $0.token.name == name }
    }
}

// The token, with its secret this once.
public struct RemoteTokenCreated: Codable, Hashable, Sendable {
    public var token: RemoteToken
    public var secret: String

    public init(token: RemoteToken, secret: String) {
        self.token = token
        self.secret = secret
    }
}

// How a client speaks MCP: over HTTP, 2026-07-28 without a protocol session or 2025-03-26 to 2025-11-25 with one; or
// as lines from a paired Mac's `osmates mcp --mac`, a session for each of its processes (ADR-0151 point 6).
public enum RemoteEra: String, Codable, Hashable, Sendable, CaseIterable {
    case modern
    case legacy
    case stdio
}

// Trusted as `osmates mcp`'s hello is: the `.remote` service takes only the helper's signature (ADR-0150 point 8).
public struct RemoteAgentHello: Codable, Hashable, Sendable {
    public var credential: RemoteCredential
    public var era: RemoteEra
    // A session osmatesd kept for this helper's predecessor, which this one takes back.
    public var resuming: RemoteSessionID?
    // The peer's address and port, such as 127.0.0.1:52144.
    public var address: String
    // What the client said in MCP, never its name or its key.
    public var reportedName: String?

    public init(
        credential: RemoteCredential, era: RemoteEra, resuming: RemoteSessionID? = nil, address: String,
        reportedName: String? = nil
    ) {
        self.credential = credential
        self.era = era
        self.resuming = resuming
        self.address = address
        self.reportedName = reportedName
    }
}

// The session osmatesd opened or gave back.
public struct RemoteAgentSession: Codable, Hashable, Sendable {
    public var id: RemoteSessionID
    public var credential: RemoteCredentialID
    public var profile: AgentProfile
    public var era: RemoteEra
    // The sequence of osmatesd's state that first listed it: a state before it says nothing of it.
    public var opened: UInt64
    // Its token's: the session ends then, in osmatesd and at the helper's next request.
    public var expiresAt: Date?

    public init(
        id: RemoteSessionID, credential: RemoteCredentialID, profile: AgentProfile, era: RemoteEra, opened: UInt64,
        expiresAt: Date? = nil
    ) {
        self.id = id
        self.credential = credential
        self.profile = profile
        self.era = era
        self.opened = opened
        self.expiresAt = expiresAt
    }
}

// Kept by osmatesd up to 2 minutes while no helper has it, or while a paired Mac's cut connection comes back
// (ADR-0150 point 9, ADR-0151 point 6).
public struct RemoteDetachedSession: Codable, Hashable, Sendable {
    public var id: RemoteSessionID
    public var credential: RemoteCredentialID
    public var era: RemoteEra
    // Where its client connected from last.
    public var address: String
    // The Mcp-Session-Id an older client sends.
    public var mcpSession: String?
    // The MCP handoff of ADR-0093 point 15, as the helper wrote it.
    public var handoff: Data?
    // The session's own, which a paired Mac's command chose; a token's sessions take the token's.
    public var profile: AgentProfile?
    // The program the other Mac found above its command, as it checked it: a paired Mac's session opens again only as
    // that client, never as one osmatesd can't name.
    public var client: AgentClient?

    public init(
        id: RemoteSessionID, credential: RemoteCredentialID, era: RemoteEra, address: String,
        mcpSession: String? = nil, handoff: Data? = nil, profile: AgentProfile? = nil, client: AgentClient? = nil
    ) {
        self.id = id
        self.credential = credential
        self.era = era
        self.address = address
        self.mcpSession = mcpSession
        self.handoff = handoff
        self.profile = profile
        self.client = client
    }
}

// What osmates-remoted follows: the settings, the sessions osmatesd still has for it, those it may take back, and for
// This Network the Macs it pins, the pairing window, the machine networks it closes out and the dials it makes.
// osmatesd never sends the helper a request, so each of these rides here (ADR-0151 point 5).
public struct RemoteHelperState: Codable, Hashable, Sendable {
    public var sequence: UInt64
    public var settings: RemoteSettings
    public var open: Set<RemoteSessionID>
    public var detached: [RemoteDetachedSession]
    public var paired: [PairedMac]
    // Until when any self-signed client may pair.
    public var pairingUntil: Date?
    // osmatesd's own networks' subnets and prefixes.
    public var machineNetworks: [IPRange]
    public var dials: [RemoteDial]
    // The person's latest ask of the device key, until the helper answers it.
    public var keyRequest: DeviceKeyRequest?
    // The device key the paired Macs know, which the helper uses and never makes again in its place.
    public var thisMac: DeviceFingerprint?
    // While the Tailnet listener is on: the passkeys that sign in and the browsers that get Web Push (ADR-0174).
    public var passkeys: [TailnetPasskey]
    // The funnel config OSMates added and the grants whose tokens the helper may keep (ADR-0194).
    public var cloud: CloudHelperState

    public init(
        sequence: UInt64, settings: RemoteSettings, open: Set<RemoteSessionID> = [],
        detached: [RemoteDetachedSession] = [], paired: [PairedMac] = [], pairingUntil: Date? = nil,
        machineNetworks: [IPRange] = [], dials: [RemoteDial] = [], keyRequest: DeviceKeyRequest? = nil,
        thisMac: DeviceFingerprint? = nil, passkeys: [TailnetPasskey] = [], cloud: CloudHelperState = CloudHelperState()
    ) {
        self.sequence = sequence
        self.settings = settings
        self.open = open
        self.detached = detached
        self.paired = paired
        self.pairingUntil = pairingUntil
        self.machineNetworks = machineNetworks
        self.dials = dials
        self.keyRequest = keyRequest
        self.thisMac = thisMac
        self.passkeys = passkeys
        self.cloud = cloud
    }

    // The helper keeps running while it serves something, osmatesd waits for a dial or the device key, or a funnel
    // OSMates added waits to be removed.
    public var needsHelper: Bool {
        settings.servesAnything || !dials.isEmpty || keyRequest != nil || cloud.funnel != nil
    }
}

// A session of a remote client, as `osmates remote connections` lists it: a token's, or a paired Mac's client's.
public struct RemoteConnection: Codable, Hashable, Sendable {
    public var session: String
    // The token's name, or the client's as `<client> on <Mac>`.
    public var client: String
    public var token: RemoteTokenID?
    public var device: RemoteDeviceID?
    // A cloud client's grant (ADR-0194).
    public var grant: CloudGrantID?
    public var era: RemoteEra
    public var address: String
    public var reportedName: String?
    public var startedAt: Date
    // False for a session osmatesd keeps while no helper has it.
    public var attached: Bool

    public init(
        session: String, client: String, token: RemoteTokenID? = nil, device: RemoteDeviceID? = nil,
        grant: CloudGrantID? = nil, era: RemoteEra, address: String, reportedName: String?, startedAt: Date,
        attached: Bool
    ) {
        self.session = session
        self.client = client
        self.token = token
        self.device = device
        self.grant = grant
        self.era = era
        self.address = address
        self.reportedName = reportedName
        self.startedAt = startedAt
        self.attached = attached
    }
}

// `osmates remote status`.
public struct RemoteStatus: Codable, Hashable, Sendable {
    public var settings: RemoteSettings
    // Where an MCP client connects while Local is on.
    public var url: String
    public var tokens: Int
    public var connections: Int
    public var helperRunning: Bool
    // This Network's listener on port 7331, as osmates-remoted last reported it, and why it fails when it does.
    public var networkListening: Bool
    public var networkProblem: String?
    // It listens, but macOS keeps OSMates off the local network, so Bonjour doesn't announce this Mac (TN3179).
    public var localNetworkDenied: Bool
    // This Mac's device certificate, which a paired Mac pins.
    public var fingerprint: DeviceFingerprint?
    // Set when the key needs the person, as This Network's listener or a connection out found it: Allow… for
    // `needsPermission`, else a new key.
    public var deviceKey: DeviceKeyProblem?
    public var pairedMacs: Int
    public var reachedMacs: Int
    // The Tailnet listener, as osmates-remoted last reported it while it is on: its name and address when it serves.
    public var tailnet: TailnetState
    public var passkeys: Int
    // Cloud Clients, as osmates-remoted last reported them while they are on: the URL a connector takes when they
    // serve (ADR-0194).
    public var cloud: CloudState
    public var cloudGrants: Int

    public init(
        settings: RemoteSettings, url: String = LocalListener.url, tokens: Int, connections: Int, helperRunning: Bool,
        networkListening: Bool = false, networkProblem: String? = nil, localNetworkDenied: Bool = false,
        fingerprint: DeviceFingerprint? = nil, deviceKey: DeviceKeyProblem? = nil, pairedMacs: Int = 0,
        reachedMacs: Int = 0, tailnet: TailnetState = .off, passkeys: Int = 0, cloud: CloudState = .off,
        cloudGrants: Int = 0
    ) {
        self.settings = settings
        self.url = url
        self.tokens = tokens
        self.connections = connections
        self.helperRunning = helperRunning
        self.networkListening = networkListening
        self.networkProblem = networkProblem
        self.localNetworkDenied = localNetworkDenied
        self.fingerprint = fingerprint
        self.deviceKey = deviceKey
        self.pairedMacs = pairedMacs
        self.reachedMacs = reachedMacs
        self.tailnet = tailnet
        self.passkeys = passkeys
        self.cloud = cloud
        self.cloudGrants = cloudGrants
    }
}
