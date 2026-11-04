import Foundation

// What an egress rule and a DNS answer name (ADR-0086).
extension IPAddress {
    public var bytes: [UInt8] {
        switch self {
        case .ipv4(let address): address.octets
        case .ipv6(let address): address.bytes
        }
    }

    // IPv4 in the NAT64 well-known prefix (RFC 6052), mapped (RFC 4291 2.5.5.2) or in 6to4 (RFC 3056), which the
    // registries judge as the IPv4 address it carries.
    public var embeddedIPv4: IPv4Address? {
        guard case .ipv6(let address) = self else { return nil }
        let bytes = address.bytes
        func ipv4(_ at: Int) -> IPv4Address {
            IPv4Address(bytes[at..<at + 4].reduce(0) { $0 << 8 | UInt32($1) })
        }
        if IPRange.nat64.contains(self) || IPRange.mapped.contains(self) {
            return ipv4(12)
        }
        if IPRange.sixToFour.contains(self) {
            return ipv4(2)
        }
        return nil
    }

    // IANA's special-purpose address registries, with Teredo; an embedded IPv4 address goes by IPv4's.
    public var isGloballyReachable: Bool {
        if let embedded = embeddedIPv4 {
            return IPAddress.ipv4(embedded).isGloballyReachable
        }
        if IPRange.globallyReachableExceptions.contains(where: { $0.contains(self) }) {
            return true
        }
        return !IPRange.notGloballyReachable.contains { $0.contains(self) }
    }
}

// An address range in CIDR notation, both families; a bare address is a range of one.
public struct IPRange: Hashable, Sendable, CustomStringConvertible {
    public let address: IPAddress
    public let prefixLength: Int

    public init?(address: IPAddress, prefixLength: Int) {
        let width = address.bytes.count * 8
        guard (0...width).contains(prefixLength) else { return nil }
        self.address = Self.masked(address, prefixLength)
        self.prefixLength = prefixLength
    }

    public init?(_ text: some StringProtocol) {
        let parts = text.split(separator: "/", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), let address = IPAddress(parts[0]) else { return nil }
        let width = address.bytes.count * 8
        var prefixLength = width
        if parts.count == 2 {
            guard !parts[1].isEmpty, parts[1].allSatisfy(\.isASCII), parts[1].allSatisfy(\.isNumber),
                parts[1].count <= 3, let length = Int(parts[1])
            else { return nil }
            prefixLength = length
        }
        self.init(address: address, prefixLength: prefixLength)
    }

    public var isIPv6: Bool {
        if case .ipv6 = address { true } else { false }
    }

    public func contains(_ candidate: IPAddress) -> Bool {
        let bytes = candidate.bytes
        guard bytes.count == address.bytes.count else { return false }
        return Self.masked(candidate, prefixLength) == address
    }

    public var description: String {
        prefixLength == address.bytes.count * 8 ? address.description : "\(address)/\(prefixLength)"
    }

    private static func masked(_ address: IPAddress, _ prefixLength: Int) -> IPAddress {
        var bytes = address.bytes
        for index in bytes.indices {
            let bits = prefixLength - index * 8
            bytes[index] &= bits >= 8 ? 0xFF : bits <= 0 ? 0 : UInt8(0xFF << (8 - bits) & 0xFF)
        }
        switch address {
        case .ipv4: return .ipv4(IPv4Address(bytes.reduce(0) { $0 << 8 | UInt32($1) }))
        case .ipv6: return IPv6Address(bytes: bytes).map(IPAddress.ipv6) ?? address
        }
    }

    private static func known(_ text: String) -> IPRange {
        guard let range = IPRange(text) else { preconditionFailure("\(text) is a range") }
        return range
    }

    static let nat64 = known("64:ff9b::/96")
    static let mapped = known("::ffff:0:0/96")
    static let sixToFour = known("2002::/16")

    // IANA IPv4 and IPv6 Special-Purpose Address Registries, the rows whose Globally Reachable is False, and Teredo
    // (2001::/32), which is N/A there.
    public static let notGloballyReachable: [IPRange] = [
        "0.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8", "169.254.0.0/16", "172.16.0.0/12",
        "192.0.0.0/24", "192.0.2.0/24", "192.168.0.0/16", "198.18.0.0/15", "198.51.100.0/24", "203.0.113.0/24",
        "240.0.0.0/4", "255.255.255.255/32",
        "::1/128", "::/128", "64:ff9b:1::/48", "100::/64", "100:0:0:1::/64", "2001::/23", "2001::/32",
        "2001:db8::/32", "3fff::/20", "5f00::/16", "fc00::/7", "fe80::/10",
    ].map(known)

    // Rows inside the ones above that the registries mark globally reachable.
    static let globallyReachableExceptions: [IPRange] = [
        "192.0.0.9/32", "192.0.0.10/32", "2001:1::1/128", "2001:1::2/128", "2001:1::3/128", "2001:3::/32",
        "2001:4:112::/48", "2001:20::/28", "2001:30::/28",
    ].map(known)
}

extension IPRange: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let text = try container.decode(String.self)
        guard let range = IPRange(text) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "\"\(text)\" is not a range")
        }
        self = range
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }
}
