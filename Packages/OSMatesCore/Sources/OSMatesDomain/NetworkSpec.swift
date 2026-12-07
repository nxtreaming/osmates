import Foundation

// A virtual network that VMs join: its addressing and DHCP reservations. Port forwards go through the guest agent
// instead of vmnet's rules (ADR-0084).
//
// A spec is immutable once a network has been created from it; changing a reservation means creating a new network.
public struct NetworkSpec: Codable, Hashable, Sendable {
    public enum Mode: String, Codable, Sendable, CaseIterable {
        // VMs reach each other, the host and, through NAT, the outside world.
        case shared
        // VMs reach each other and the host only.
        case hostOnly

        // As `--network` and `vm list` print it.
        public var label: String {
            switch self {
            case .shared: "shared"
            case .hostOnly: "host-only"
            }
        }
    }

    public var name: String
    public var mode: Mode
    // The IPv4 subnet. When `nil`, the system picks a free /24; reservations need an explicit subnet.
    public var subnet: IPv4Subnet?
    public var dhcpReservations: [DHCPReservation]
    // The Mac's interface a shared network's NAT sends through, such as a VPN's `utun`; the routing table's default
    // interface when `nil` (ADR-0078).
    public var externalInterface: String?
    // vmnet's 1500 when `nil`. Only a worker sets it, from the Mac's internet route for a direct run's network of its
    // own (`RunNetworkSpecs`), so it is never encoded: a spec file, a lease and a listing name none (ADR-0078 point 12,
    // amended).
    public var mtu: Int?

    public static let mtus = 1280...1500

    private enum CodingKeys: String, CodingKey {
        case name, mode, subnet, dhcpReservations, externalInterface
    }

    public init(
        name: String,
        mode: Mode = .shared,
        subnet: IPv4Subnet? = nil,
        dhcpReservations: [DHCPReservation] = [],
        externalInterface: String? = nil,
        mtu: Int? = nil
    ) {
        self.name = name
        self.mode = mode
        self.subnet = subnet
        self.dhcpReservations = dhcpReservations
        self.externalInterface = externalInterface
        self.mtu = mtu
    }

    // "lab (host-only)", as `osmates status` and Settings list a running network.
    public var listed: String {
        "\(name) (\(mode.label))"
    }

    // Only a name and a kind, as a library machine's network has (ADR-0148).
    public var isPlain: Bool {
        subnet == nil && dhcpReservations.isEmpty && externalInterface == nil && mtu == nil
    }

    public func validate() throws {
        guard !name.trimmingCharacters(in: .whitespaces).isEmpty else { throw NetworkSpecError.emptyName }
        if let externalInterface {
            guard mode == .shared else { throw NetworkSpecError.externalInterfaceNeedsSharedMode }
            // IFNAMSIZ less its terminator.
            guard (1...15).contains(externalInterface.count),
                externalInterface.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) })
            else { throw NetworkSpecError.invalidExternalInterface(externalInterface) }
        }
        if let mtu, !Self.mtus.contains(mtu) { throw NetworkSpecError.invalidMTU(mtu) }
        guard let subnet else {
            if !dhcpReservations.isEmpty { throw NetworkSpecError.subnetRequired }
            return
        }
        try subnet.validate()

        var reservedMACs = Set<MACAddress>()
        var reservedAddresses = Set<IPv4Address>()
        for reservation in dhcpReservations {
            guard !reservation.macAddress.isMulticast else {
                throw NetworkSpecError.multicastMACAddress(reservation.macAddress)
            }
            try subnet.validateAssignable(reservation.ipAddress)
            guard reservedMACs.insert(reservation.macAddress).inserted else {
                throw NetworkSpecError.duplicateReservation(reservation.macAddress)
            }
            guard reservedAddresses.insert(reservation.ipAddress).inserted else {
                throw NetworkSpecError.duplicateReservedAddress(reservation.ipAddress)
            }
        }
    }
}

// An IPv4 subnet in CIDR form, encoded as `"192.168.205.0/24"`.
public struct IPv4Subnet: Hashable, Sendable {
    // vmnet reserves the first, second (the host) and last address of a subnet, so the smallest usable
    // subnet is a /30.
    public static let prefixLengths = 8...30

    public var address: IPv4Address
    public var prefixLength: Int

    public init(address: IPv4Address, prefixLength: Int) {
        self.address = address
        self.prefixLength = prefixLength
    }

    public init?(_ text: some StringProtocol) {
        let parts = text.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, let address = IPv4Address(parts[0]), parts[1].isASCIIDigits(),
            let prefixLength = Int(parts[1])
        else {
            return nil
        }
        self.init(address: address, prefixLength: prefixLength)
    }

    public var mask: IPv4Address {
        IPv4Address.mask(prefixLength: prefixLength)
    }

    // The address vmnet gives the host on this subnet: the second address.
    public var hostAddress: IPv4Address {
        IPv4Address(address.value + 1)
    }

    public func contains(_ candidate: IPv4Address) -> Bool {
        candidate.value & mask.value == address.value
    }

    // The subnet of that prefix length that holds `member`.
    public init(containing member: IPv4Address, prefixLength: Int) {
        self.init(
            address: IPv4Address(member.value & IPv4Address.mask(prefixLength: prefixLength).value),
            prefixLength: prefixLength)
    }

    public func overlaps(_ other: IPv4Subnet) -> Bool {
        let shorter = IPv4Address.mask(prefixLength: min(prefixLength, other.prefixLength)).value
        return address.value & shorter == other.address.value & shorter
    }

    // The addresses vmnet's DHCP can give a machine: past the Mac's, before the broadcast.
    public var assignable: ClosedRange<IPv4Address> {
        IPv4Address(hostAddress.value + 1)...IPv4Address((address.value | ~mask.value) - 1)
    }

    // RFC 1918's three blocks, the only ones a network of the library's takes: another subnet would hide its part of
    // the internet from the Mac.
    public static let privateBlocks = [
        IPv4Subnet(address: IPv4Address(0x0A00_0000), prefixLength: 8),
        IPv4Subnet(address: IPv4Address(0xAC10_0000), prefixLength: 12),
        IPv4Subnet(address: IPv4Address(0xC0A8_0000), prefixLength: 16),
    ]

    func validate() throws(NetworkSpecError) {
        guard Self.prefixLengths.contains(prefixLength) else { throw .invalidPrefixLength(prefixLength) }
        guard address.value & ~mask.value == 0 else { throw .subnetHasHostBits(self) }
    }

    // Throws unless `candidate` can be given to a VM: inside the subnet and not one of the addresses vmnet
    // reserves.
    func validateAssignable(_ candidate: IPv4Address) throws(NetworkSpecError) {
        guard contains(candidate) else { throw .addressOutsideSubnet(candidate) }
        let broadcast = address.value | ~mask.value
        guard candidate.value > hostAddress.value, candidate.value < broadcast else {
            throw .reservedAddress(candidate)
        }
    }
}

extension IPv4Subnet: CustomStringConvertible {
    public var description: String {
        "\(address)/\(prefixLength)"
    }
}

extension IPv4Subnet: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let text = try container.decode(String.self)
        guard let subnet = IPv4Subnet(text) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "\"\(text)\" is not a subnet")
        }
        self = subnet
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }
}

// Gives the VM with `macAddress` the same address every time it asks for a lease.
public struct DHCPReservation: Codable, Hashable, Sendable {
    public var macAddress: MACAddress
    public var ipAddress: IPv4Address

    public init(macAddress: MACAddress, ipAddress: IPv4Address) {
        self.macAddress = macAddress
        self.ipAddress = ipAddress
    }
}

public enum NetworkSpecError: Error, Equatable, Sendable {
    case emptyName
    case subnetRequired
    case invalidPrefixLength(Int)
    case subnetHasHostBits(IPv4Subnet)
    case addressOutsideSubnet(IPv4Address)
    case reservedAddress(IPv4Address)
    case multicastMACAddress(MACAddress)
    case duplicateReservation(MACAddress)
    case duplicateReservedAddress(IPv4Address)
    case externalInterfaceNeedsSharedMode
    case invalidExternalInterface(String)
    case invalidMTU(Int)
}

extension NetworkSpecError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .emptyName:
            "The network needs a name."
        case .subnetRequired:
            "DHCP reservations need an explicit subnet."
        case .invalidPrefixLength(let length):
            "A prefix length of \(length) is not supported; use \(IPv4Subnet.prefixLengths.lowerBound) to \(IPv4Subnet.prefixLengths.upperBound)."
        case .subnetHasHostBits(let subnet):
            "\(subnet) has host bits set; use the network address."
        case .addressOutsideSubnet(let address):
            "\(address) is outside the network's subnet."
        case .reservedAddress(let address):
            "\(address) is reserved for the network, the host or broadcast."
        case .multicastMACAddress(let address):
            "\(address) is a multicast address and cannot identify a VM."
        case .duplicateReservation(let address):
            "\(address) has more than one DHCP reservation."
        case .duplicateReservedAddress(let address):
            "\(address) is reserved for more than one VM."
        case .externalInterfaceNeedsSharedMode:
            "Only a shared network has an external interface."
        case .invalidExternalInterface(let name):
            "\"\(name)\" is not an interface name: use 1 to 15 letters and digits, such as utun4."
        case .invalidMTU(let mtu):
            "An MTU of \(mtu) is not supported; use \(NetworkSpec.mtus.lowerBound) to \(NetworkSpec.mtus.upperBound)."
        }
    }
}
