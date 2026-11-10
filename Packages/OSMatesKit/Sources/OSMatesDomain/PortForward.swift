import Foundation

public enum ForwardTransport: String, Codable, Hashable, Sendable, CaseIterable {
    case tcp
    case udp
}

public enum IPAddress: Hashable, Sendable {
    case ipv4(IPv4Address)
    case ipv6(IPv6Address)

    public init?(_ text: some StringProtocol) {
        if let address = IPv4Address(text) {
            self = .ipv4(address)
        } else if let address = IPv6Address(text) {
            self = .ipv6(address)
        } else {
            return nil
        }
    }

    public var isLoopback: Bool {
        switch self {
        case .ipv4(let address): address.octets[0] == 127
        case .ipv6(let address): address.isLoopback
        }
    }

    // Unspecified, broadcast, multicast and link-local addresses name no one address of the guest's own.
    public var isForwardable: Bool {
        switch self {
        case .ipv4(let address):
            address.value != 0 && address.value != .max && !(224...239).contains(address.octets[0])
        case .ipv6(let address):
            !address.isUnspecified && !address.isMulticast && !address.isLinkLocal
        }
    }
}

extension IPAddress: CustomStringConvertible {
    public var description: String {
        switch self {
        case .ipv4(let address): address.description
        case .ipv6(let address): address.description
        }
    }
}

public enum ForwardTarget: Hashable, Sendable {
    case localhost
    case address(IPAddress)

    public init?(_ text: String) {
        if text == "localhost" {
            self = .localhost
        } else if let address = IPAddress(text) {
            self = .address(address)
        } else {
            return nil
        }
    }

    // `localhost:80`, `127.0.0.53:53` or `[::1]:9000`.
    public func endpoint(_ port: UInt16) -> String {
        switch self {
        case .localhost: "localhost:\(port)"
        case .address(.ipv4(let address)): "\(address):\(port)"
        case .address(.ipv6(let address)): "[\(address)]:\(port)"
        }
    }
}

extension ForwardTarget: CustomStringConvertible {
    public var description: String {
        switch self {
        case .localhost: "localhost"
        case .address(let address): address.description
        }
    }
}

extension ForwardTarget: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let text = try container.decode(String.self)
        guard let target = ForwardTarget(text) else {
            throw DecodingError.dataCorruptedError(
                in: container, debugDescription: "\"\(text)\" is neither localhost nor an address")
        }
        self = target
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }
}

public struct PortForward: Codable, Hashable, Sendable {
    public struct Key: Codable, Hashable, Sendable, Comparable {
        public var transport: ForwardTransport
        public var hostPort: UInt16

        public init(transport: ForwardTransport = .tcp, hostPort: UInt16) {
            self.transport = transport
            self.hostPort = hostPort
        }

        // `8080`, `8080/tcp` or `15353/udp`.
        public init(parsing text: String) throws(PortForwardError) {
            let (rest, transport) = try PortForward.transport(of: text)
            guard rest.isASCIIDigits() else { throw .malformedKey(text) }
            guard let port = UInt16(rest), port > 0 else { throw .invalidPort(rest) }
            self.init(transport: transport, hostPort: port)
        }

        public var spoken: String {
            "Mac port \(hostPort) (\(transport.rawValue))"
        }

        public static func < (lhs: Key, rhs: Key) -> Bool {
            (lhs.hostPort, lhs.transport.rawValue) < (rhs.hostPort, rhs.transport.rawValue)
        }
    }

    public static let maximumPerMachine = 32
    // macOS lets only root bind a lower port to an address (XNU in_pcb.c), and OSMates binds only 127.0.0.1 and ::1.
    public static let lowestHostPort: UInt16 = 1024

    public var transport: ForwardTransport
    public var hostPort: UInt16
    public var guest: ForwardTarget
    public var guestPort: UInt16

    public init(
        transport: ForwardTransport = .tcp, hostPort: UInt16, guest: ForwardTarget = .localhost, guestPort: UInt16
    ) {
        self.transport = transport
        self.hostPort = hostPort
        self.guest = guest
        self.guestPort = guestPort
    }

    // `<mac-port>[:[<guest-address>:]<guest-port>][/tcp|/udp]`, IPv6 in brackets.
    public init(parsing text: String) throws(PortForwardError) {
        let (rest, transport) = try Self.transport(of: text)
        let mac: Substring
        var address: Substring?
        var guestPort: Substring?
        var bracketed = false
        if let open = rest.firstIndex(of: "[") {
            guard open != rest.startIndex, rest[rest.index(before: open)] == ":", let close = rest.lastIndex(of: "]"),
                close > open, rest[rest.index(after: close)...].hasPrefix(":")
            else { throw .malformed(text) }
            mac = rest[..<rest.index(before: open)]
            address = rest[rest.index(after: open)..<close]
            guestPort = rest[rest.index(close, offsetBy: 2)...]
            bracketed = true
            guard !mac.contains(":") else { throw .malformed(text) }
        } else {
            let parts = rest.split(separator: ":", omittingEmptySubsequences: false)
            switch parts.count {
            case 1: mac = parts[0]
            case 2: (mac, guestPort) = (parts[0], parts[1])
            case 3: (mac, address, guestPort) = (parts[0], parts[1], parts[2])
            default: throw .malformed(text)
            }
        }
        let hostPort = try Self.port(mac, in: text)
        var target = ForwardTarget.localhost
        if let address, address != "localhost" || bracketed {
            switch IPAddress(address) {
            case .ipv6(let parsed)? where bracketed: target = .address(.ipv6(parsed))
            case .ipv4(let parsed)? where !bracketed: target = .address(.ipv4(parsed))
            default: throw .malformed(text)
            }
        }
        var port = hostPort
        if let guestPort {
            port = try Self.port(guestPort, in: text)
        }
        self.init(transport: transport, hostPort: hostPort, guest: target, guestPort: port)
        try validate()
    }

    fileprivate static func transport(of text: String) throws(PortForwardError) -> (String, ForwardTransport) {
        guard let slash = text.lastIndex(of: "/") else { return (text, .tcp) }
        guard let transport = ForwardTransport(rawValue: String(text[text.index(after: slash)...])) else {
            throw .malformed(text)
        }
        return (String(text[..<slash]), transport)
    }

    private static func port(_ text: Substring, in whole: String) throws(PortForwardError) -> UInt16 {
        guard text.isASCIIDigits() else { throw .malformed(whole) }
        guard let port = UInt16(text), port > 0 else { throw .invalidPort(String(text)) }
        return port
    }

    public var key: Key {
        Key(transport: transport, hostPort: hostPort)
    }

    public func validate() throws(PortForwardError) {
        guard hostPort >= Self.lowestHostPort else { throw .privilegedPort(hostPort) }
        guard guestPort > 0 else { throw .invalidPort("0") }
        if case .address(let address) = guest, !address.isForwardable {
            throw .notAGuestAddress(address.description)
        }
    }

    public static func validate(_ forwards: [PortForward]) throws(PortForwardError) {
        var keys = Set<Key>()
        for forward in forwards {
            try forward.validate()
            guard keys.insert(forward.key).inserted else { throw .duplicate(forward.key) }
        }
        guard forwards.count <= maximumPerMachine else { throw .tooMany }
    }

    // A request's removals, then its additions, on a machine's forwards, checked whole.
    public static func changing(
        _ forwards: [PortForward], adding additions: [PortForward], removing removals: [Key], of machine: String
    ) throws(PortForwardError) -> [PortForward] {
        var forwards = forwards
        var removed = Set<Key>()
        for key in removals {
            guard removed.insert(key).inserted else { throw .namedTwice(key) }
            guard forwards.contains(where: { $0.key == key }) else { throw .noSuchForward(key, machine: machine) }
            forwards.removeAll { $0.key == key }
        }
        var added = Set<Key>()
        for forward in additions {
            guard added.insert(forward.key).inserted else { throw .namedTwice(forward.key) }
            forwards = adding(forward, to: forwards)
        }
        try validate(forwards)
        return forwards
    }

    // Replaces the forward of the same key in its place.
    public static func adding(_ forward: PortForward, to forwards: [PortForward]) -> [PortForward] {
        var forwards = forwards
        if let index = forwards.firstIndex(where: { $0.key == forward.key }) {
            forwards[index] = forward
        } else {
            forwards.append(forward)
        }
        return forwards
    }

    public var summary: String {
        "\(transport.rawValue) \(hostPort) to \(guest.endpoint(guestPort)) in the guest"
    }
}

extension PortForward: CustomStringConvertible {
    public var description: String {
        let suffix = transport == .udp ? "/udp" : ""
        switch guest {
        case .localhost where guestPort == hostPort: return "\(hostPort)\(suffix)"
        case .localhost: return "\(hostPort):\(guestPort)\(suffix)"
        case .address: return "\(hostPort):\(guest.endpoint(guestPort))\(suffix)"
        }
    }
}

extension PortForward.Key: CustomStringConvertible {
    public var description: String {
        transport == .udp ? "\(hostPort)/udp" : "\(hostPort)"
    }
}

public enum PortForwardError: Error, Equatable, Sendable {
    case privilegedPort(UInt16)
    case invalidPort(String)
    case notAGuestAddress(String)
    case duplicate(PortForward.Key)
    case namedTwice(PortForward.Key)
    case tooMany
    case malformed(String)
    case malformedKey(String)
    case noSuchForward(PortForward.Key, machine: String)
    case forwardedByAnother(PortForward.Key, machine: String)
}

extension PortForwardError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .privilegedPort(let port):
            "Mac port \(port) is below 1024: macOS lets only root bind ports below 1024 to 127.0.0.1 and ::1, and "
                + "OSMates listens on no other address. Use 1024 or above, such as \(UInt32(port) + 8000):\(port)."
        case .invalidPort(let text):
            "\(text) is not a port: use 1 to 65535, and 1024 or above on the Mac."
        case .notAGuestAddress(let text):
            "A forward reaches the guest itself: localhost, 127.0.0.0/8, [::1], or an address the guest has. \(text) "
                + "is not one."
        case .duplicate(let key):
            "\(key.spoken) is forwarded twice."
        case .namedTwice(let key):
            "\(key.spoken) is named twice in one change."
        case .tooMany:
            "A machine has \(PortForward.maximumPerMachine) forwards at most."
        case .malformed(let text):
            "\"\(text)\" is not a forward: use <mac-port>[:[<guest-address>:]<guest-port>][/tcp|/udp], such as "
                + "8080:80, 15353:53/udp or 9000:[::1]:9000."
        case .malformedKey(let text):
            "\"\(text)\" is not a forwarded Mac port: use <mac-port>[/tcp|/udp], such as 8080 or 15353/udp."
        case .noSuchForward(let key, let machine):
            "\(machine) has no forward of \(key.spoken)."
        case .forwardedByAnother(let key, let machine):
            "\(key.spoken) already forwards to \(machine)."
        }
    }
}

public struct ForwardStatus: Codable, Hashable, Sendable {
    public enum State: Codable, Hashable, Sendable {
        case listening
        case unavailable(String)
        case stopped
    }

    public var forward: PortForward
    public var state: State
    public var connections: Int
    // Peers off the Mac's loopback, datagrams too large, or too many.
    public var dropped: Int

    public init(forward: PortForward, state: State, connections: Int = 0, dropped: Int = 0) {
        self.forward = forward
        self.state = state
        self.connections = connections
        self.dropped = dropped
    }
}

extension ForwardStatus.State: EncodedCases {
    public enum EncodedCase: String, CaseIterable, Hashable, Sendable {
        case listening, unavailable, stopped
    }

    public var encodedCase: EncodedCase {
        switch self {
        case .listening: .listening
        case .unavailable: .unavailable
        case .stopped: .stopped
        }
    }
}

extension ForwardStatus.State {
    public init(from decoder: any Decoder) throws {
        let coded = try CaseDecoder<EncodedCase>(decoder)
        switch coded.name {
        case .listening: self = .listening
        case .unavailable: self = .unavailable(try coded.value("reason"))
        case .stopped: self = .stopped
        }
    }

    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .listening, .stopped: try CaseEncoder.name(encodedCase, to: encoder)
        case .unavailable(let reason):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(reason, "reason")
        }
    }
}
