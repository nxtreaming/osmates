import Foundation
import OSMatesDomain

// The filter's own forms of addresses: fixed-size values, so that a frame's decision allocates nothing.

// The low 48 bits, in the order of the wire.
struct MAC: Hashable, Sendable, CustomStringConvertible {
    var value: UInt64

    static let broadcast = MAC(value: 0xFFFF_FFFF_FFFF)

    init(value: UInt64) {
        self.value = value & 0xFFFF_FFFF_FFFF
    }

    init(_ address: MACAddress) {
        self.init(value: address.bytes.reduce(0) { $0 << 8 | UInt64($1) })
    }

    var isGroup: Bool { value >> 40 & 1 == 1 }

    var description: String {
        (0..<6).map { String(format: "%02x", UInt8(truncatingIfNeeded: value >> UInt64(40 - 8 * $0))) }
            .joined(separator: ":")
    }
}

struct IPv6Bits: Hashable, Sendable {
    var high: UInt64
    var low: UInt64

    static let zero = IPv6Bits(high: 0, low: 0)

    init(high: UInt64, low: UInt64) {
        self.high = high
        self.low = low
    }

    init(_ bytes: some Collection<UInt8>) {
        var high: UInt64 = 0
        var low: UInt64 = 0
        for (index, byte) in bytes.prefix(16).enumerated() {
            if index < 8 { high = high << 8 | UInt64(byte) } else { low = low << 8 | UInt64(byte) }
        }
        self.init(high: high, low: low)
    }

    var bytes: [UInt8] {
        (0..<8).map { UInt8(truncatingIfNeeded: high >> UInt64(56 - 8 * $0)) }
            + (0..<8).map { UInt8(truncatingIfNeeded: low >> UInt64(56 - 8 * $0)) }
    }

    var isLinkLocal: Bool { high >> 54 == 0x3FA }
    var isMulticast: Bool { high >> 56 == 0xFF }
    // ffX1::/16, which serves loopback alone (RFC 4291 2.7).
    var isInterfaceLocalMulticast: Bool { high >> 56 == 0xFF && high >> 48 & 0x0F == 1 }
    var isUnspecified: Bool { self == .zero }

    func masked(_ prefixLength: Int) -> IPv6Bits {
        func mask(_ bits: Int) -> UInt64 { bits >= 64 ? .max : bits <= 0 ? 0 : ~(UInt64.max >> UInt64(bits)) }
        return IPv6Bits(high: high & mask(prefixLength), low: low & mask(prefixLength - 64))
    }
}

enum HostAddress: Hashable, Sendable, CustomStringConvertible {
    case v4(UInt32)
    case v6(IPv6Bits)

    init(_ address: IPAddress) {
        switch address {
        case .ipv4(let address): self = .v4(address.value)
        case .ipv6(let address): self = .v6(IPv6Bits(address.bytes))
        }
    }

    var domain: IPAddress {
        switch self {
        case .v4(let value): .ipv4(IPv4Address(value))
        case .v6(let bits): IPv6Address(bytes: bits.bytes).map(IPAddress.ipv6) ?? .ipv6(.loopback)
        }
    }

    var isIPv6: Bool {
        if case .v6 = self { true } else { false }
    }

    var description: String { domain.description }

    // HostBoundary's ranges and interface-local multicast as bit tests (ADR-0153).
    var isNever: Bool {
        switch self {
        case .v4(let value):
            let first = value >> 24
            return first == 0 || first == 127
        case .v6(let bits):
            return (bits.high == 0 && (bits.low <= 1 || bits.low >> 32 == 0xFFFF)) || bits.isInterfaceLocalMulticast
        }
    }

    var isIPv6Multicast: Bool {
        if case .v6(let bits) = self { bits.isMulticast } else { false }
    }
}

// A compiled range: the masked address and its prefix length, compared without allocating.
struct AddressRange: Hashable, Sendable {
    var address: HostAddress
    var prefixLength: Int

    init(_ range: IPRange) {
        address = HostAddress(range.address)
        prefixLength = range.prefixLength
    }

    init(address: HostAddress, prefixLength: Int) {
        self.prefixLength = prefixLength
        switch address {
        case .v4(let value):
            self.address = .v4(prefixLength == 0 ? 0 : value & ~(UInt32.max >> UInt32(min(prefixLength, 32))))
        case .v6(let bits):
            self.address = .v6(bits.masked(prefixLength))
        }
    }

    func contains(_ candidate: HostAddress) -> Bool {
        switch (address, candidate) {
        case (.v4(let base), .v4(let value)):
            prefixLength == 0 || value & ~(UInt32.max >> UInt32(min(prefixLength, 32))) == base
        case (.v6(let base), .v6(let bits)):
            bits.masked(prefixLength) == base
        default:
            false
        }
    }
}

// The Mac's addresses as the filter compares them: HostAddresses' sets in the filter's own form.
struct CompiledHosts: Sendable {
    let source: HostAddresses
    let loopback: Set<HostAddress>
    let mac: Set<HostAddress>

    // The loopback set keeps only what the static test misses, lo0's aliases, so that it is empty on most Macs.
    init(_ source: HostAddresses) {
        self.source = source
        loopback = Set(source.loopback.map(HostAddress.init).filter { !$0.isNever })
        mac = Set(source.mac.map(HostAddress.init))
    }

    func isNever(_ address: HostAddress) -> Bool {
        address.isNever || (!loopback.isEmpty && loopback.contains(address))
    }

    func classify(_ address: HostAddress) -> HostDestination {
        if isNever(address) { return .never }
        return mac.contains(address) ? .host : .elsewhere
    }

    func classifyFrame(_ address: HostAddress, toMacMAC: Bool) -> HostDestination {
        if case .v6(let bits) = address, bits.isLinkLocal { return toMacMAC ? .host : .elsewhere }
        return classify(address)
    }
}
