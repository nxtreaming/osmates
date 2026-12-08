import CryptoKit
import Foundation

// A browser in the person's tailnet at this Mac's tailnet name: passkeys, the machines, questions and Web Push, with TLS
// ending on the Mac under the certificate Tailscale issues for the name (ADR-0174).
public enum TailnetListener {
    public static let port: UInt16 = 7332
    // A signed-in page's session lasts at most this, and ends sooner without a request.
    public static let sessionLifetime: Duration = .seconds(12 * 60 * 60)
    public static let sessionIdle: Duration = .seconds(30 * 60)
    // A link that adds a passkey, and a WebAuthn challenge, each work once.
    public static let inviteLifetime: TimeInterval = 10 * 60
    public static let challengeLifetime: Duration = .seconds(2 * 60)
    // Secure, HttpOnly, SameSite=Strict, Path=/ and no Domain, so a sibling name can't set it.
    public static let cookie = "__Host-osm"
    // Requests without a session reach the helper's checks at most this often a second.
    public static let unauthenticatedPerSecond = 20
    public static let maximumBody = 64 * 1024

    public static func origin(_ name: TailnetName) -> String { "https://\(name):\(port)" }
    public static func host(_ name: TailnetName) -> String { "\(name):\(port)" }
}

// This Mac's MagicDNS name, `<mac>.<tailnet>.ts.net`: ts.net is a public suffix, so each tailnet is a site of its own.
public struct TailnetName: Hashable, Sendable, Codable, LosslessStringConvertible {
    public static let suffix = ".ts.net"

    public let rawValue: String

    // As `tailscale status` writes it, with or without the root's dot.
    public init?(_ description: String) {
        var text = description.lowercased()
        if text.hasSuffix(".") { text.removeLast() }
        let labels = text.split(separator: ".", omittingEmptySubsequences: false)
        guard text.hasSuffix(Self.suffix), text.utf8.count <= 253, labels.count >= 4,
            labels.allSatisfy(Self.isLabel)
        else { return nil }
        rawValue = text
    }

    private static func isLabel(_ label: Substring) -> Bool {
        guard (1...63).contains(label.utf8.count), label.first != "-", label.last != "-" else { return false }
        return label.utf8.allSatisfy {
            (UInt8(ascii: "a")...UInt8(ascii: "z")).contains($0) || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0)
                || $0 == UInt8(ascii: "-")
        }
    }

    public var description: String { rawValue }

    // The WebAuthn relying party is the name itself, never `ts.net` or the tailnet.
    public var rpIDHash: Data { Data(SHA256.hash(data: Data(rawValue.utf8))) }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let text = try container.decode(String.self)
        guard let name = TailnetName(text) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "\(text) is not a tailnet name")
        }
        self = name
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

// This Mac in its tailnet, as Tailscale's command line says: its MagicDNS name, its tailnet addresses, and the names the
// tailnet issues certificates for.
public struct TailnetSelf: Hashable, Sendable {
    public var name: TailnetName
    public var addresses: [IPAddress]
    public var issuesCertificates: Bool
    // The tailnet's policy gives this Mac the `funnel` node attribute (ADR-0194).
    public var canFunnel: Bool

    public init(name: TailnetName, addresses: [IPAddress], issuesCertificates: Bool, canFunnel: Bool = false) {
        self.name = name
        self.addresses = addresses
        self.issuesCertificates = issuesCertificates
        self.canFunnel = canFunnel
    }
}

// Why the Tailnet listener doesn't serve, as osmates-remoted found it.
public enum TailnetProblem: Error, Codable, Hashable, Sendable {
    // No `tailscale` command in the places Tailscale installs it.
    case noTailscale
    // Tailscale runs but this Mac isn't connected to a tailnet, or has no MagicDNS name.
    case notConnected
    // The tailnet doesn't issue HTTPS certificates: the person turns them on in Tailscale's admin console.
    case httpsOff(TailnetName)
    // `tailscale cert` failed, with what it said.
    case certificate(String)
    // Port 7332 on the tailnet addresses is held, or macOS refused it.
    case cannotListen(String)
    // A `tailscale` command failed in a way no case above names: the command, how it ended and what it said.
    case commandFailed(String)

    public var reason: String {
        switch self {
        case .noTailscale: "Tailscale isn't installed on this Mac"
        case .notConnected: "this Mac isn't connected to a tailnet"
        case .httpsOff(let name): "the tailnet doesn't issue HTTPS certificates for \(name)"
        case .certificate(let said): "Tailscale didn't give a certificate: \(said)"
        case .cannotListen(let said): "port \(TailnetListener.port) can't be used: \(said)"
        case .commandFailed(let failure): failure
        }
    }
}

// What the Tailnet listener does now, as osmates-remoted reported it.
public enum TailnetState: Codable, Hashable, Sendable {
    case off
    case starting
    case serving(TailnetName)
    case failed(TailnetProblem)

    public var name: TailnetName? {
        if case .serving(let name) = self { name } else { nil }
    }

    // The address a browser in the tailnet opens.
    public var url: String? { name.map { TailnetListener.origin($0) + "/" } }
}

// A passkey the person added on a phone or a computer in the tailnet: a device, as a paired Mac is (ADR-0174).
public struct Passkey: Codable, Hashable, Sendable, Identifiable {
    public static let maximumCredential = 1023
    public static let maximumSubscriptions = 8

    public var id: RemoteDeviceID
    public var name: String
    // The relying party: a passkey made at one name doesn't sign in at another.
    public var site: TailnetName
    public var credential: Data
    // Its P-256 SubjectPublicKeyInfo, as the browser's getPublicKey() gave it.
    public var publicKey: Data
    public var signCount: UInt32
    public var addedAt: Date
    public var lastSeenAt: Date?
    public var subscriptions: [PushSubscription]

    public init(
        id: RemoteDeviceID = .passkey(), name: String, site: TailnetName, credential: Data, publicKey: Data,
        signCount: UInt32 = 0, addedAt: Date, lastSeenAt: Date? = nil, subscriptions: [PushSubscription] = []
    ) {
        self.id = id
        self.name = name
        self.site = site
        self.credential = credential
        self.publicKey = publicKey
        self.signCount = signCount
        self.addedAt = Date(timeIntervalSince1970: addedAt.timeIntervalSince1970.rounded(.down))
        self.lastSeenAt = lastSeenAt.map { Date(timeIntervalSince1970: $0.timeIntervalSince1970.rounded(.down)) }
        self.subscriptions = subscriptions
    }

    // The trail names it as it names a paired Mac, its key's fingerprint included.
    public var reference: DeviceReference {
        DeviceReference(id: id, name: name, fingerprint: DeviceFingerprint(spki: publicKey))
    }

    // What the app and the command line list: no subscription's keys.
    public var listing: PasskeyListing {
        PasskeyListing(
            id: id, name: name, site: site, fingerprint: DeviceFingerprint(spki: publicKey), addedAt: addedAt,
            lastSeenAt: lastSeenAt, notifications: subscriptions.count)
    }
}

public struct PasskeyListing: Codable, Hashable, Sendable, Identifiable {
    public var id: RemoteDeviceID
    public var name: String
    public var site: TailnetName
    public var fingerprint: DeviceFingerprint
    public var addedAt: Date
    public var lastSeenAt: Date?
    // The browsers that get Web Push for it.
    public var notifications: Int

    public init(
        id: RemoteDeviceID, name: String, site: TailnetName, fingerprint: DeviceFingerprint, addedAt: Date,
        lastSeenAt: Date?, notifications: Int
    ) {
        self.id = id
        self.name = name
        self.site = site
        self.fingerprint = fingerprint
        self.addedAt = addedAt
        self.lastSeenAt = lastSeenAt
        self.notifications = notifications
    }
}

// A browser's Push API subscription: where to send, and the keys RFC 8291 encrypts to.
public struct PushSubscription: Codable, Hashable, Sendable {
    public var endpoint: String
    // The browser's P-256 point, uncompressed.
    public var p256dh: Data
    public var auth: Data
    public var addedAt: Date

    // The browsers' own push services: the helper posts nowhere else, so a page can't aim it at another host.
    public static let services = [
        "web.push.apple.com", "fcm.googleapis.com", "updates.push.services.mozilla.com", "notify.windows.com",
    ]

    public init?(endpoint: String, p256dh: Data, auth: Data, addedAt: Date) {
        guard endpoint.utf8.count <= 2048, let url = URL(string: endpoint), Self.isService(url),
            p256dh.count == 65, p256dh.first == 0x04,
            (try? P256.KeyAgreement.PublicKey(x963Representation: p256dh)) != nil, auth.count == 16
        else { return nil }
        self.endpoint = endpoint
        self.p256dh = p256dh
        self.auth = auth
        self.addedAt = Date(timeIntervalSince1970: addedAt.timeIntervalSince1970.rounded(.down))
    }

    // HTTPS on the default port to a service's host or one under it, with nothing but a path and a query.
    public static func isService(_ url: URL) -> Bool {
        guard url.scheme == "https", url.port == nil, url.user() == nil, url.password() == nil, url.fragment() == nil,
            let host = url.host()?.lowercased()
        else { return false }
        return services.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    public var url: URL? { URL(string: endpoint) }
}

// Settings > Remote > Add a Passkey…: a link that works once within 10 minutes; osmatesd keeps only its digest.
public struct PasskeyInvite: Codable, Hashable, Sendable {
    public var link: String
    public var site: TailnetName
    public var expiresAt: Date

    public init(link: String, site: TailnetName, expiresAt: Date) {
        self.link = link
        self.site = site
        self.expiresAt = expiresAt
    }

    // 128 random bits in base64url, after `#`, so no log or Referer carries it.
    public static func makeCode() -> String {
        SymmetricKey(size: .bits128).withUnsafeBytes { Base64URL.encode(Data($0)) }
    }

    public static func isCode(_ text: String) -> Bool {
        text.utf8.count == 22 && Base64URL.decode(text)?.count == 16
    }

    public static func link(_ site: TailnetName, code: String) -> String {
        TailnetListener.origin(site) + "/passkeys/new#" + code
    }
}

// What the helper hands osmatesd once it checked a browser's new passkey (ADR-0174).
public struct PasskeyRegistration: Codable, Hashable, Sendable {
    public var code: String
    public var name: String
    public var site: TailnetName
    public var credential: Data
    public var publicKey: Data
    public var signCount: UInt32

    public init(code: String, name: String, site: TailnetName, credential: Data, publicKey: Data, signCount: UInt32) {
        self.code = code
        self.name = name
        self.site = site
        self.credential = credential
        self.publicKey = publicKey
        self.signCount = signCount
    }
}

// A passkey as osmates-remoted follows it in osmatesd's state: what sign-in and Web Push need.
public struct TailnetPasskey: Codable, Hashable, Sendable {
    public var id: RemoteDeviceID
    public var credential: Data
    public var publicKey: Data
    public var signCount: UInt32
    public var subscriptions: [PushSubscription]

    public init(_ passkey: Passkey) {
        id = passkey.id
        credential = passkey.credential
        publicKey = passkey.publicKey
        signCount = passkey.signCount
        subscriptions = passkey.subscriptions
    }
}

// A question as the browser shows it: what the app's sheet says, never the asking program's path or key.
public struct WebQuestion: Codable, Hashable, Sendable {
    public var id: ApprovalID
    public var summary: String
    public var client: String
    public var machine: String?
    // For This Session, For 24 Hours or Always, when the question offers them; Allow alone otherwise.
    public var durations: [GrantDuration]
    public var expiresAt: Date

    public init(_ question: ApprovalRequest) {
        id = question.id
        summary = GuestText.printable(question.subject.summary)
        client = GuestText.printable(question.client.name)
        machine = question.subject.machineName.map(GuestText.printable)
        durations = question.durations
        expiresAt = question.expiresAt
    }
}

// A Web Push message: never guest text, only names the person gave and the question's id (ADR-0174).
public struct WebPushNotice: Codable, Hashable, Sendable {
    public var mac: String
    public var machine: String?
    public var question: ApprovalID

    public init(mac: String, machine: String?, question: ApprovalID) {
        self.mac = mac
        self.machine = machine
        self.question = question
    }

    public var payload: Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return (try? encoder.encode(self)) ?? Data()
    }
}
