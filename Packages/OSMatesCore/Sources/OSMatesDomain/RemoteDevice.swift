import CryptoKit
import Foundation

// This Network: the remote API over mTLS on every interface, announced over Bonjour (ADR-0263).
public enum NetworkListener {
    public static let port: UInt16 = 7331
    public static let serviceType = "_osmates._tcp"
}

// A device that is the person on this Mac: the RFC 7638 thumbprint of a paired device's TLS key, or `key-` and 12
// lowercase hexadecimal digits this Mac gives a passkey.
public struct RemoteDeviceID: Hashable, Sendable, Codable, LosslessStringConvertible, Comparable {
    static let passkeyPrefix = "key-"

    public let rawValue: String

    public static func passkey() -> RemoteDeviceID {
        RemoteDeviceID(unchecked: passkeyPrefix + UUID().uuidString.lowercased().filter(\.isHexDigit).prefix(12))
    }

    private init(unchecked rawValue: String) {
        self.rawValue = rawValue
    }

    // `point` is a P-256 key's 64 bytes, x and y.
    init(thumbprintOf point: Data) {
        self.init(unchecked: JWK(point: point).thumbprint)
    }

    public init?(_ description: String) {
        guard Self.isPasskey(description) || Self.isThumbprint(description) else { return nil }
        rawValue = description
    }

    private static func isPasskey(_ text: String) -> Bool {
        text.hasPrefix(passkeyPrefix)
            && text.dropFirst(passkeyPrefix.count).isASCIIHex(count: 12, allowingUppercase: false)
    }

    // 32 bytes in the one base64url form they have.
    private static func isThumbprint(_ text: String) -> Bool {
        text.utf8.count == 43 && Base64URL.decode(text).map(Base64URL.encode) == text
    }

    public var isPasskey: Bool { rawValue.hasPrefix(Self.passkeyPrefix) }
    public var isThumbprint: Bool { Self.isThumbprint(rawValue) }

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
        hex = SHA256.hash(data: spki).hexText
    }

    public init?(hex: String) {
        guard hex.isASCIIHex(count: 64, allowingUppercase: false) else { return nil }
        self.hex = hex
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

    // Four groups of four.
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

// A device's name, as it reported it or the person typed it: printable, at most 64 characters, never empty.
public enum DeviceName {
    public static let maximumLength = 64

    public static func checked(_ name: String) -> String? {
        let printable = GuestText.printable(name).trimmingCharacters(in: .whitespaces)
        guard !printable.isEmpty, printable.count <= maximumLength, printable == name else { return nil }
        return printable
    }

    // As a device may call itself, or say its model: 1 to 64 Unicode scalars, all printable.
    public static func isSayable(_ name: String) -> Bool {
        (1...maximumLength).contains(name.unicodeScalars.count) && GuestText.printable(name) == name
            && !name.allSatisfy(\.isWhitespace)
    }

    // This Mac's own, cut to fit.
    public static func own(_ name: String) -> String {
        let printable = GuestText.printable(name).trimmingCharacters(in: .whitespaces)
        let cut = String(printable.prefix(maximumLength)).trimmingCharacters(in: .whitespaces)
        return cut.isEmpty ? "Mac" : cut
    }
}

// A paired device as the trail and a session's origin name it.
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

// devices.json under Application Support/OSMates/Remote, which osmatesd alone writes.
public struct RemoteDeviceBook: Codable, Hashable, Sendable {
    // This Mac's device certificate's, as osmates-remoted reported it.
    public var thisMac: DeviceFingerprint?
    // The browsers' passkeys at this Mac's tailnet name, each a device (ADR-0174).
    public var passkeys: [Passkey]

    public init(thisMac: DeviceFingerprint? = nil, passkeys: [Passkey] = []) {
        self.thisMac = thisMac
        self.passkeys = passkeys
    }
}

public enum RemoteDeviceProblem: Error, Hashable, Sendable, Worded {
    case noSuchMac(String)
    case ambiguous(String)
    case badAddress(String)

    public func description(in words: Wording) -> String {
        switch self {
        case .noSuchMac(let name): words("There is no paired device \(GuestText.quoted(name)).")
        case .ambiguous(let name):
            words(
                """
                Two paired devices are named \(GuestText.quoted(name)); name one by the id the list of devices \
                shows.
                """)
        case .badAddress(let address):
            words(
                """
                \(GuestText.quoted(address)) is not a Mac's name or address, with a port from 1 to 65535 if it has \
                one.
                """)
        }
    }
}

// `osmates remote devices`: the devices that may connect here, and the Macs this one reaches.
public struct RemoteDevices: Codable, Hashable, Sendable {
    public struct Paired: Codable, Hashable, Sendable {
        public var id: RemoteDeviceID
        public var name: String
        public var kind: PairedDevice.Kind
        public var model: String?
        public var fingerprint: DeviceFingerprint
        public var pairedAt: Date
        public var lastSeenAt: Date?

        public init(_ device: PairedDevice) {
            id = device.id
            name = device.name
            kind = device.kind
            model = device.model
            fingerprint = device.fingerprint
            pairedAt = device.pairedAt
            lastSeenAt = device.lastUsedAt
        }
    }

    public struct Reached: Codable, Hashable, Sendable {
        public var id: RemoteDeviceID
        public var name: String
        public var fingerprint: DeviceFingerprint
        // Where it answered last.
        public var address: String
        public var pairedAt: Date

        public init(_ mac: KnownMac) {
            id = mac.id
            name = mac.name
            fingerprint = mac.fingerprint
            address = (mac.lastAddress ?? mac.addresses.first)?.text ?? ""
            pairedAt = mac.pairedAt
        }
    }

    public var thisMac: DeviceFingerprint?
    public var paired: [Paired]
    public var reached: [Reached]
    public var passkeys: [PasskeyListing]

    public init(
        thisMac: DeviceFingerprint?, paired: [Paired], reached: [Reached], passkeys: [PasskeyListing] = []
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
        var port = NetworkListener.port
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

    // For a sentence, where a Mac goes by the name it announces.
    public var name: String {
        if case .service(let name) = self { name } else { description }
    }

    public var description: String {
        switch self {
        case .host(let host, let port):
            let shown = host.contains(":") ? "[\(host)]" : host
            return port == NetworkListener.port ? shown : "\(shown):\(port)"
        case .service(let name):
            return Self.servicePrefix + name
        }
    }
}

// What the other Mac's osmatesd found above `osmates mcp --mac`, with the profile it asked for (ADR-0279).
public struct DeviceMCPHello: Codable, Hashable, Sendable {
    public var client: AgentClient
    public var profile: AgentProfile

    public init(client: AgentClient, profile: AgentProfile) {
        self.client = client
        self.profile = profile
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

// A paired Mac stands for the client above its `osmates mcp --mac` (ADR-0150 point 8, ADR-0279).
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

    // `remote:<token id>`, `remote:<device id>:<client key>` or `remote:<grant id>`.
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
    // Listening, but macOS keeps OSMates off the local network, so Bonjour doesn't announce this Mac (TN3179).
    case localNetworkDenied
    // The port is held, or macOS refused it, and why.
    case failed(FailureReason)
    // This Mac's device key doesn't serve without the person.
    case keyRefused(DeviceKeyProblem)

    public var isListening: Bool { self == .listening || self == .localNetworkDenied }
}

// Read with the keychain's dialogs off: the helper never waits on one in the background.
public enum DeviceKeyProblem: String, Codable, Hashable, Sendable, CaseIterable {
    // A build the key's access list doesn't name, or a locked login keychain; Allow… reads it with the dialog.
    case needsPermission
    // The person said no in that dialog.
    case denied
    // The key or its certificate is gone, or isn't the one the paired devices know.
    case missing
    // The keychain refused it otherwise.
    case unreadable

    // Only a new key, which every paired device pairs with again, is left.
    public var needsNewKey: Bool { self != .needsPermission }

    // What each surface says before how it offers to go on.
    public var reason: String { reason(in: .english) }

    public func reason(in words: Wording) -> String {
        switch self {
        case .needsPermission: words("this Mac's device key needs your permission after an update")
        case .denied: words("the keychain didn't give this Mac's device key to OSMates")
        case .missing: words("this Mac's device key is gone from the login keychain")
        case .unreadable: words("the login keychain doesn't read this Mac's device key")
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

// `osmates remote key new`: the new key, and the devices that must pair again.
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

// A connection to another Mac that osmatesd asks osmates-remoted to make (ADR-0279).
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

// A dial in osmatesd's state for the helper.
public struct RemoteDial: Codable, Hashable, Sendable {
    public var id: RemoteDialID
    public var to: KnownMacDial

    public init(id: RemoteDialID = RemoteDialID(), to: KnownMacDial) {
        self.id = id
        self.to = to
    }
}

// What the helper answers a dial: the socket comes with it as the request's attachment (ADR-0084 point 10).
public enum RemoteDialOutcome: Codable, Hashable, Sendable {
    case connected
    // What the other Mac said of a machine this one sends there, without a socket.
    case answered(ArrivalAnswer)
    case failed(FailureReason)
    // This Mac's device key doesn't serve without the person, whether or not This Network is on.
    case keyRefused(DeviceKeyProblem)
}
