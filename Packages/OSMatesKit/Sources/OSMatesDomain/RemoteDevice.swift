import CryptoKit
import Foundation

// This Network: mTLS on port 7331 of every interface between the person's Macs (ADR-0151).
public enum DeviceProtocol {
    // Two Macs on different versions refuse each other and say which to update.
    public static let version = 1
    public static let versionField = "OSMates-Device-Protocol"
    public static let port: UInt16 = 7331
    public static let serviceType = "_osmates._tcp"
    public static let textRecord = ["v": "1"]
    // The certificate's subject, which names nothing of the person's.
    public static let subject = "OSMates device"

    public enum Route: String, Codable, Hashable, Sendable, CaseIterable {
        case pair = "/v1/pair"
        case events = "/v1/events"
        case mcp = "/v1/mcp"
        // A machine's view, named by `machine` in the query; binary view messages after the host's opening (ADR-0174).
        case view = "/v1/view"
    }

    // A view's request target: its route and the machine, which the host reads from the query alone.
    public static func viewTarget(machine: String) -> String {
        var components = URLComponents()
        components.path = Route.view.rawValue
        components.queryItems = [URLQueryItem(name: "machine", value: machine)]
        return components.string ?? Route.view.rawValue
    }

    // The machine of a view's request target; nil for another target, none, or more than one.
    public static func viewMachine(of target: String) -> String? {
        guard let components = URLComponents(string: target), components.path == Route.view.rawValue,
            let items = components.queryItems, items.count == 1, items[0].name == "machine",
            let machine = items[0].value, (1...maximumMachineName).contains(machine.utf8.count)
        else { return nil }
        return machine
    }

    public static let maximumMachineName = 256

    // An MCP line, as `osmates mcp` takes them on standard input; a screenshot's result is the largest.
    public static let maximumLine = 16 << 20
    // Any other frame: a pairing message, an event or an answer.
    public static let maximumFrame = 1 << 20
    // A Mac's name as the other Mac shows it.
    public static let maximumName = 64
    // The machines and questions an event lists.
    public static let maximumMachines = 512
    public static let maximumQuestions = 64
}

// A device that is the person on this Mac, by an id this Mac gives it: `mac-` for a paired Mac, `key-` for a passkey,
// and 12 lowercase hexadecimal digits.
public struct RemoteDeviceID: Hashable, Sendable, Codable, LosslessStringConvertible, Comparable {
    static let macPrefix = "mac-"
    static let passkeyPrefix = "key-"

    public let rawValue: String

    public init() {
        rawValue = Self.macPrefix + UUID().uuidString.lowercased().filter(\.isHexDigit).prefix(12)
    }

    public static func passkey() -> RemoteDeviceID {
        RemoteDeviceID(unchecked: passkeyPrefix + UUID().uuidString.lowercased().filter(\.isHexDigit).prefix(12))
    }

    private init(unchecked rawValue: String) {
        self.rawValue = rawValue
    }

    public init?(_ description: String) {
        guard description.hasPrefix(Self.macPrefix) || description.hasPrefix(Self.passkeyPrefix),
            description.dropFirst(4).isASCIIHex(count: 12, allowingUppercase: false)
        else { return nil }
        rawValue = description
    }

    public var isPasskey: Bool { rawValue.hasPrefix(Self.passkeyPrefix) }

    public var description: String { rawValue }

    public static func < (lhs: RemoteDeviceID, rhs: RemoteDeviceID) -> Bool { lhs.rawValue < rhs.rawValue }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let text = try container.decode(String.self)
        guard let id = RemoteDeviceID(text) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "\(text) is not a device's id")
        }
        self = id
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

// The SHA-256 of a device certificate's SubjectPublicKeyInfo, in lowercase hexadecimal: what a pairing pins.
public struct DeviceFingerprint: Hashable, Sendable, Codable, CustomStringConvertible {
    public let hex: String

    public init(spki: Data) {
        hex = SHA256.hash(data: spki).map { String(format: "%02x", $0) }.joined()
    }

    public init?(hex: String) {
        guard hex.isASCIIHex(count: 64, allowingUppercase: false) else { return nil }
        self.hex = hex
    }

    // A P-256 point as SecKeyCopyExternalRepresentation gives it: 04, X and Y.
    public init?(p256Point point: Data) {
        guard let spki = Self.p256SPKI(point) else { return nil }
        self.init(spki: spki)
    }

    // RFC 5480's SubjectPublicKeyInfo for id-ecPublicKey on prime256v1, which only the point follows.
    static let p256Prefix = Data([
        0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01, 0x06, 0x08, 0x2A, 0x86, 0x48,
        0xCE, 0x3D, 0x03, 0x01, 0x07, 0x03, 0x42, 0x00,
    ])

    public static func p256SPKI(_ point: Data) -> Data? {
        guard point.count == 65, point.first == 0x04 else { return nil }
        return p256Prefix + point
    }

    // Four groups of four, as both Macs show it beside the code.
    public var short: String {
        stride(from: 0, to: 16, by: 4).map { offset in
            let start = hex.index(hex.startIndex, offsetBy: offset)
            return hex[start..<hex.index(start, offsetBy: 4)].uppercased()
        }.joined(separator: " ")
    }

    public var description: String { hex }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let text = try container.decode(String.self)
        guard let fingerprint = DeviceFingerprint(hex: text) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "not a SHA-256 in hexadecimal")
        }
        self = fingerprint
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(hex)
    }
}

// A Mac's name as the other Mac reported it: printable, at most 64 characters, never empty.
public enum DeviceName {
    public static func checked(_ name: String) -> String? {
        let printable = GuestText.printable(name).trimmingCharacters(in: .whitespaces)
        guard !printable.isEmpty, printable.count <= DeviceProtocol.maximumName, printable == name else { return nil }
        return printable
    }

    // This Mac's own, cut to fit.
    public static func own(_ name: String) -> String {
        let printable = GuestText.printable(name).trimmingCharacters(in: .whitespaces)
        let cut = String(printable.prefix(DeviceProtocol.maximumName)).trimmingCharacters(in: .whitespaces)
        return cut.isEmpty ? "Mac" : cut
    }
}

// A Mac that may connect to this one: the person typed its code here (ADR-0151 point 4).
public struct PairedMac: Codable, Hashable, Sendable, Identifiable {
    public var id: RemoteDeviceID
    public var name: String
    public var fingerprint: DeviceFingerprint
    public var pairedAt: Date
    public var lastSeenAt: Date?

    public init(
        id: RemoteDeviceID = RemoteDeviceID(), name: String, fingerprint: DeviceFingerprint, pairedAt: Date,
        lastSeenAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.fingerprint = fingerprint
        self.pairedAt = Date(timeIntervalSince1970: pairedAt.timeIntervalSince1970.rounded(.down))
        self.lastSeenAt = lastSeenAt.map { Date(timeIntervalSince1970: $0.timeIntervalSince1970.rounded(.down)) }
    }

    // What the trail records of it: never a code or a nonce.
    public var reference: DeviceReference {
        DeviceReference(id: id, name: name, fingerprint: fingerprint)
    }
}

// A Mac this one reaches: the person confirmed here that it said it paired with this Mac.
public struct RemoteMac: Codable, Hashable, Sendable, Identifiable {
    public var id: RemoteDeviceID
    public var name: String
    public var fingerprint: DeviceFingerprint
    // As the person typed it or Bonjour resolved it: a name or an address, with a port when not 7331.
    public var address: String
    public var pairedAt: Date
    public var lastSeenAt: Date?

    public init(
        id: RemoteDeviceID = RemoteDeviceID(), name: String, fingerprint: DeviceFingerprint, address: String,
        pairedAt: Date, lastSeenAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.fingerprint = fingerprint
        self.address = address
        self.pairedAt = Date(timeIntervalSince1970: pairedAt.timeIntervalSince1970.rounded(.down))
        self.lastSeenAt = lastSeenAt.map { Date(timeIntervalSince1970: $0.timeIntervalSince1970.rounded(.down)) }
    }
}

// A paired Mac as the trail and a session's origin name it.
public struct DeviceReference: Codable, Hashable, Sendable {
    public var id: RemoteDeviceID
    public var name: String
    public var fingerprint: DeviceFingerprint

    public init(id: RemoteDeviceID, name: String, fingerprint: DeviceFingerprint) {
        self.id = id
        self.name = name
        self.fingerprint = fingerprint
    }
}

// It only brings the question forward (ADR-0077 point 7, ADR-0151 point 7).
public struct RemoteApprovalLink: Hashable, Sendable {
    static let host = "mac"

    public var mac: RemoteDeviceID
    public var question: ApprovalID

    public init(mac: RemoteDeviceID, question: ApprovalID) {
        self.mac = mac
        self.question = question
    }

    public var url: URL {
        URL(string: "\(ApprovalID.scheme)://\(Self.host)/\(mac)/approval/\(question)") ?? URL(filePath: "/")
    }

    // Exactly the links `url` makes, else nil.
    public init?(url: URL) {
        guard url.scheme == ApprovalID.scheme, url.host() == Self.host, url.user() == nil, url.password() == nil,
            url.port == nil, url.query() == nil, url.fragment() == nil
        else { return nil }
        let parts = url.path(percentEncoded: true).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 4, parts[0].isEmpty, parts[2] == "approval", let mac = RemoteDeviceID(String(parts[1])),
            let question = ApprovalID(String(parts[3]))
        else { return nil }
        self.init(mac: mac, question: question)
    }
}

// devices.json under Application Support/OSMates/Remote, which osmatesd alone writes.
public struct RemoteDeviceBook: Codable, Hashable, Sendable {
    // This Mac's device certificate's, as osmates-remoted reported it.
    public var thisMac: DeviceFingerprint?
    public var paired: [PairedMac]
    public var reached: [RemoteMac]
    // The browsers' passkeys at this Mac's tailnet name, each a device (ADR-0174).
    public var passkeys: [Passkey]

    public init(
        thisMac: DeviceFingerprint? = nil, paired: [PairedMac] = [], reached: [RemoteMac] = [],
        passkeys: [Passkey] = []
    ) {
        self.thisMac = thisMac
        self.paired = paired
        self.reached = reached
        self.passkeys = passkeys
    }

    // By id or name: ids are unique, and a name two lists hold needs its id.
    public func find(_ name: String) throws(RemoteDeviceProblem) -> DeviceMatch {
        if let id = RemoteDeviceID(name) {
            if let mac = paired.first(where: { $0.id == id }) { return .paired(mac) }
            if let mac = reached.first(where: { $0.id == id }) { return .reached(mac) }
            if let passkey = passkeys.first(where: { $0.id == id }) { return .passkey(passkey) }
            throw .noSuchMac(name)
        }
        let matches =
            paired.filter { $0.name == name }.map(DeviceMatch.paired)
            + reached.filter { $0.name == name }.map(DeviceMatch.reached)
            + passkeys.filter { $0.name == name }.map(DeviceMatch.passkey)
        guard let match = matches.first else { throw .noSuchMac(name) }
        guard matches.count == 1 else { throw .ambiguous(name) }
        return match
    }

    // A Mac this one reaches, by id or name.
    public func reachedMac(_ name: String) throws(RemoteDeviceProblem) -> RemoteMac {
        let found = reached.filter { $0.id.rawValue == name || $0.name == name }
        guard let mac = found.first else { throw .noSuchMac(name) }
        guard found.count == 1 else { throw .ambiguous(name) }
        return mac
    }

    public var listing: RemoteDevices {
        RemoteDevices(thisMac: thisMac, paired: paired, reached: reached, passkeys: passkeys.map(\.listing))
    }
}

public enum DeviceMatch: Hashable, Sendable {
    case paired(PairedMac)
    case reached(RemoteMac)
    case passkey(Passkey)
}

public enum RemoteDeviceProblem: Error, Hashable, Sendable, CustomStringConvertible {
    case noSuchMac(String)
    case ambiguous(String)
    case badAddress(String)

    public var description: String {
        switch self {
        case .noSuchMac(let name): "No Mac or passkey \(GuestText.quoted(name)) is paired with this one."
        case .ambiguous(let name):
            "Two paired devices are named \(GuestText.quoted(name)); name one by the id the list of devices shows."
        case .badAddress(let address):
            "\(GuestText.quoted(address)) is not a Mac's name or address, with a port from 1 to 65535 if it has one."
        }
    }
}

// `osmates remote devices`: the Macs that may connect here and those this Mac reaches.
public struct RemoteDevices: Codable, Hashable, Sendable {
    public var thisMac: DeviceFingerprint?
    public var paired: [PairedMac]
    public var reached: [RemoteMac]
    public var passkeys: [PasskeyListing]

    public init(
        thisMac: DeviceFingerprint?, paired: [PairedMac], reached: [RemoteMac], passkeys: [PasskeyListing] = []
    ) {
        self.thisMac = thisMac
        self.paired = paired
        self.reached = reached
        self.passkeys = passkeys
    }
}

// A name without a dot or a colon is taken for a Bonjour instance of `_osmates._tcp`.
public enum DeviceAddress: Hashable, Sendable, CustomStringConvertible {
    case host(String, port: UInt16)
    case service(String)

    static let servicePrefix = "bonjour:"

    public init(_ text: String) throws(RemoteDeviceProblem) {
        let text = text.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix(Self.servicePrefix) {
            self = try Self.service(String(text.dropFirst(Self.servicePrefix.count)), text)
            return
        }
        var host = text
        var port = DeviceProtocol.port
        if text.hasPrefix("[") {
            guard let close = text.firstIndex(of: "]") else { throw .badAddress(text) }
            host = String(text[text.index(after: text.startIndex)..<close])
            let rest = text[text.index(after: close)...]
            if !rest.isEmpty {
                guard rest.hasPrefix(":"), let number = UInt16(rest.dropFirst()), number > 0 else {
                    throw .badAddress(text)
                }
                port = number
            }
            guard IPv6Address(host.split(separator: "%").first ?? "") != nil else { throw .badAddress(text) }
        } else if text.filter({ $0 == ":" }).count == 1, let colon = text.firstIndex(of: ":") {
            host = String(text[..<colon])
            guard let number = UInt16(text[text.index(after: colon)...]), number > 0 else { throw .badAddress(text) }
            port = number
        } else if !text.contains("."), !text.contains(":") {
            self = try Self.service(text, text)
            return
        }
        let allowed = host.unicodeScalars.allSatisfy {
            $0.isASCII
                && ($0.properties.isAlphabetic || ("0"..."9").contains($0) || ".-:%_".unicodeScalars.contains($0))
        }
        guard !host.isEmpty, host.count <= 253, allowed else { throw .badAddress(text) }
        self = .host(host, port: port)
    }

    // A DNS-SD instance name is one label of at most 63 bytes.
    private static func service(_ name: String, _ text: String) throws(RemoteDeviceProblem) -> DeviceAddress {
        guard !name.isEmpty, name.utf8.count <= 63, GuestText.printable(name) == name else { throw .badAddress(text) }
        return .service(name)
    }

    public var description: String {
        switch self {
        case .host(let host, let port):
            let shown = host.contains(":") ? "[\(host)]" : host
            return port == DeviceProtocol.port ? shown : "\(shown):\(port)"
        case .service(let name):
            return Self.servicePrefix + name
        }
    }
}

// What the other Mac's osmatesd found above `osmates mcp --mac`, with the profile it asked for (ADR-0151 point 6).
public struct DeviceMCPHello: Codable, Hashable, Sendable {
    public var client: AgentClient
    public var profile: AgentProfile
    // A session the host kept 2 minutes after its connection was cut, which this one takes back.
    public var resuming: RemoteSessionID?

    public init(client: AgentClient, profile: AgentProfile, resuming: RemoteSessionID? = nil) {
        self.client = client
        self.profile = profile
        self.resuming = resuming
    }

    // A program's client as the host keys it: a guest's or a token's can't come from another Mac.
    public var checked: DeviceMCPHello? {
        guard [.team, .apple, .adHoc, .unsigned, .unidentified].contains(client.kind),
            !client.key.isEmpty, client.key.utf8.count <= 4096, !client.key.hasPrefix(AgentClient.guestKeyPrefix),
            !client.key.hasPrefix(AgentClient.remoteKeyPrefix), !client.name.isEmpty, client.name.count <= 256
        else { return nil }
        var checked = self
        checked.client.name = GuestText.printable(client.name)
        checked.client.organization = client.organization.map(GuestText.printable)
        checked.client.signer = client.signer.map(GuestText.printable)
        checked.client.executable = nil
        checked.client.reportedName = client.reportedName.map(GuestText.printable)
        return checked
    }
}

// A paired Mac stands for the client above its `osmates mcp --mac` (ADR-0150 point 8, ADR-0151 point 6).
// A cloud client stands for its grant, by the access token it sent (ADR-0194).
public enum RemoteCredential: Codable, Hashable, Sendable {
    case token(RemoteTokenDigest)
    case device(RemoteDeviceID, DeviceMCPHello)
    case cloud(RemoteTokenDigest)
}

// The credential as osmatesd keeps it with a session: never a token's digest, only its id.
public enum RemoteCredentialID: Codable, Hashable, Sendable {
    case token(RemoteTokenID)
    // The paired Mac and the key of the client the other Mac found.
    case device(RemoteDeviceID, client: String)
    case cloud(CloudGrantID)

    public var token: RemoteTokenID? {
        if case .token(let id) = self { id } else { nil }
    }

    public var device: RemoteDeviceID? {
        if case .device(let id, _) = self { id } else { nil }
    }

    public var grant: CloudGrantID? {
        if case .cloud(let id) = self { id } else { nil }
    }

    // `remote:<token id>`, `remote:<device id>:<client key>` (ADR-0151 point 6) or `remote:<grant id>`.
    public var clientKey: String {
        switch self {
        case .token(let id): AgentClient.remoteKeyPrefix + id.rawValue
        case .device(let id, let client): AgentClient.remoteKeyPrefix + id.rawValue + ":" + client
        case .cloud(let id): AgentClient.remoteKeyPrefix + id.rawValue
        }
    }

    public init?(clientKey: String) {
        guard clientKey.hasPrefix(AgentClient.remoteKeyPrefix) else { return nil }
        let rest = clientKey.dropFirst(AgentClient.remoteKeyPrefix.count)
        if let token = RemoteTokenID(String(rest)) {
            self = .token(token)
        } else if let grant = CloudGrantID(String(rest)) {
            self = .cloud(grant)
        } else if let colon = rest.firstIndex(of: ":"), let device = RemoteDeviceID(String(rest[..<colon])),
            rest.index(after: colon) < rest.endIndex
        {
            self = .device(device, client: String(rest[rest.index(after: colon)...]))
        } else {
            return nil
        }
    }
}

// What This Network's listener does now, as osmates-remoted reported it.
public enum RemoteNetworkState: Codable, Hashable, Sendable {
    case off
    case starting
    case listening
    // The port is held, or macOS refused it, and why.
    case failed(String)
    // This Mac's device key doesn't serve without the person.
    case keyRefused(DeviceKeyProblem)

    public var isListening: Bool { self == .listening }
}

// Read with the keychain's dialogs off: the helper never waits on one in the background (ADR-0151 point 3).
public enum DeviceKeyProblem: String, Codable, Hashable, Sendable, CaseIterable {
    // A build the key's access list doesn't name, or a locked login keychain; Allow… reads it with the dialog.
    case needsPermission
    // The person said no in that dialog.
    case denied
    // The key or its certificate is gone, or isn't the one the paired Macs know.
    case missing
    // The keychain refused it otherwise.
    case unreadable

    // Only a new key, which every paired Mac pairs with again, is left.
    public var needsNewKey: Bool { self != .needsPermission }

    // What each surface says before how it offers to go on.
    public var reason: String {
        switch self {
        case .needsPermission: "this Mac's device key needs your permission after an update"
        case .denied: "the keychain didn't give this Mac's device key to OSMates"
        case .missing: "this Mac's device key is gone from the login keychain"
        case .unreadable: "the login keychain doesn't read this Mac's device key"
        }
    }
}

// What the person asks of the device key through osmatesd's state, which osmates-remoted carries out once each.
public struct DeviceKeyRequest: Codable, Hashable, Sendable {
    public enum Action: String, Codable, Hashable, Sendable {
        // The key read once with the keychain's dialog, in the person's session.
        case allow
        // A new key and certificate in place of the old.
        case renew
    }

    public var number: UInt64
    public var action: Action

    public init(number: UInt64, action: Action) {
        self.number = number
        self.action = action
    }
}

public enum DeviceKeyOutcome: Codable, Hashable, Sendable {
    // The key serves: the same one after an allow, a new one after a renewal.
    case ready(DeviceFingerprint)
    case refused(DeviceKeyProblem)

    public var isReady: Bool {
        if case .ready = self { true } else { false }
    }
}

// `osmates remote key new`: the new key, and the Macs that must pair again.
public struct DeviceKeyRenewal: Codable, Hashable, Sendable {
    public var status: RemoteStatus
    public var dropped: [DeviceReference]

    public init(status: RemoteStatus, dropped: [DeviceReference]) {
        self.status = status
        self.dropped = dropped
    }
}

// osmates-remoted's start: its device certificate's fingerprint, which `osmates remote status` prints.
public struct RemoteHelperHello: Codable, Hashable, Sendable {
    public var fingerprint: DeviceFingerprint?

    public init(fingerprint: DeviceFingerprint?) {
        self.fingerprint = fingerprint
    }
}

// An outgoing connection osmatesd asks osmates-remoted to make for the app or the command line (ADR-0151 point 5).
public struct RemoteDialID: Hashable, Sendable, Codable, LosslessStringConvertible {
    public let rawValue: String

    public init() {
        rawValue = "dial-" + UUID().uuidString.lowercased().filter(\.isHexDigit).prefix(12)
    }

    public init?(_ description: String) {
        guard description.hasPrefix("dial-"),
            description.dropFirst(5).isASCIIHex(count: 12, allowingUppercase: false)
        else { return nil }
        rawValue = description
    }

    public var description: String { rawValue }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let text = try container.decode(String.self)
        guard let id = RemoteDialID(text) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "\(text) is not a dial's id")
        }
        self = id
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

public enum RemoteDialRoute: Codable, Hashable, Sendable {
    // A pairing from this Mac's side.
    case pair
    case events
    case mcp(DeviceMCPHello)
    case view(machine: String)

    public var route: DeviceProtocol.Route {
        switch self {
        case .pair: .pair
        case .events: .events
        case .mcp: .mcp
        case .view: .view
        }
    }

    // What the dial asks for on its WebSocket's request line.
    public var target: String {
        if case .view(let machine) = self { DeviceProtocol.viewTarget(machine: machine) } else { route.rawValue }
    }
}

// A dial in osmatesd's state for the helper: where, the key to pin unless it pairs, and what for.
public struct RemoteDial: Codable, Hashable, Sendable {
    public var id: RemoteDialID
    public var address: String
    public var pin: DeviceFingerprint?
    // The Mac this one reaches, unless it pairs, and its name, which a refusal names.
    public var mac: RemoteDeviceID?
    public var name: String?
    public var route: RemoteDialRoute

    public init(
        id: RemoteDialID = RemoteDialID(), address: String, pin: DeviceFingerprint?, mac: RemoteDeviceID?,
        name: String? = nil, route: RemoteDialRoute
    ) {
        self.id = id
        self.address = address
        self.pin = pin
        self.mac = mac
        self.name = name
        self.route = route
    }
}

// What the helper answers a dial: the socket comes with it as the request's attachment (ADR-0084 point 10).
public enum RemoteDialOutcome: Codable, Hashable, Sendable {
    // The host's session for MCP, which a cut connection takes back within 2 minutes.
    case connected(session: RemoteSessionID?)
    // A ServiceError's code and text, as the host or this helper refused it.
    case failed(DeviceRefusal)
    // This Mac's device key doesn't serve without the person, whether or not This Network is on.
    case keyRefused(DeviceKeyProblem)
}

// What the app or the command line asks for: a paired Mac or an address, and a route.
public struct RemoteMacRequest: Codable, Hashable, Sendable {
    public enum Route: Codable, Hashable, Sendable {
        case pair
        case events
        // The client above the command osmatesd finds itself, from the process that asks.
        case mcp(profile: AgentProfile, resuming: RemoteSessionID?)
        // A machine of the paired Mac, by its id or name there: view messages on the socket (ADR-0174).
        case view(machine: String)
    }

    // By id or name for events and MCP; an address or a name to pair with.
    public var mac: String
    public var route: Route

    public init(mac: String, route: Route) {
        self.mac = mac
        self.route = route
    }
}

// The socket osmatesd hands over comes with this, as the reply's attachment.
public struct RemoteMacConnection: Codable, Hashable, Sendable {
    public var mac: RemoteMac?
    public var session: RemoteSessionID?

    public init(mac: RemoteMac?, session: RemoteSessionID?) {
        self.mac = mac
        self.session = session
    }
}
