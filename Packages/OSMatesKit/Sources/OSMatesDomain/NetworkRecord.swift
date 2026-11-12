import Foundation

// A library network with fixed addresses: its subnet and each machine's address, by the machine and its MAC address.
// osmatesd keeps it beside the library, outside every config.json, which names only the network and its kind. vmnet
// takes reservations only as it makes a network, so a record changes only while its network does not run (ADR-0148
// point 8, amended).
public struct NetworkRecord: Codable, Hashable, Sendable {
    public var name: String
    public var mode: NetworkSpec.Mode
    public var subnet: IPv4Subnet
    public var addresses: [FixedAddress]

    public init(name: String, mode: NetworkSpec.Mode, subnet: IPv4Subnet, addresses: [FixedAddress] = []) {
        self.name = name
        self.mode = mode
        self.subnet = subnet
        self.addresses = addresses
    }

    // What osmatesd makes the network from.
    public var spec: NetworkSpec {
        NetworkSpec(
            name: name, mode: mode, subnet: subnet,
            dhcpReservations: addresses.map { DHCPReservation(macAddress: $0.macAddress, ipAddress: $0.address) })
    }
}

public struct FixedAddress: Codable, Hashable, Sendable {
    public var machine: VirtualMachineID
    public var macAddress: MACAddress
    public var address: IPv4Address

    public init(machine: VirtualMachineID, macAddress: MACAddress, address: IPv4Address) {
        self.machine = machine
        self.macAddress = macAddress
        self.address = address
    }
}

// The records of the library's networks, one per name.
public struct NetworkRecords: Codable, Hashable, Sendable {
    public static let file = "networks.json"
    // vmnet's own pick is a /24 too.
    public static let prefixLength = 24

    public var records: [NetworkRecord]

    public init(_ records: [NetworkRecord] = []) {
        self.records = records
    }

    public func record(named name: String) -> NetworkRecord? {
        records.first { $0.name == name }
    }

    // The spec a library machine's network of a name and a kind is made from: its record's, else the plain one.
    public func spec(for network: NetworkSpec) -> NetworkSpec {
        guard network.isPlain, let record = record(named: network.name), record.mode == network.mode else {
            return network
        }
        return record.spec
    }

    // While the network runs, the spec it was made from; otherwise without the addresses of machines that left it.
    public func spec(for network: NetworkSpec, library: [MachineConfiguration], running: [NetworkSpec]) -> NetworkSpec {
        running.contains { $0.name == network.name } ? spec(for: network) : kept(by: library).spec(for: network)
    }

    // The records with those names as `earlier` has them.
    public func keeping(_ names: Set<String>, from earlier: NetworkRecords) -> NetworkRecords {
        var result = NetworkRecords(records.filter { !names.contains($0.name) })
        result.records += earlier.records.filter { names.contains($0.name) }
        result.records.sort { $0.name < $1.name }
        return result
    }

    // A library machine's fixed address on its network now, as the network's spec reserves it for its MAC address.
    public func address(
        of machine: some ConfiguredMachine, library: [MachineConfiguration], running: [NetworkSpec]
    ) -> IPv4Address? {
        guard let network = machine.daemonNetwork, let macAddress = machine.network?.macAddress else { return nil }
        return spec(for: network, library: library, running: running).dhcpReservations
            .first { $0.macAddress == macAddress }?.ipAddress
    }

    // Only the addresses of machines that still name the network, with its kind and the MAC address recorded; a record
    // left with none goes. A deleted machine's or one that moved keeps its address until its network next is made.
    public func kept(by library: [MachineConfiguration]) -> NetworkRecords {
        let machines = Dictionary(library.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return NetworkRecords(
            records.compactMap { record in
                var record = record
                record.addresses = record.addresses.filter { fixed in
                    guard let machine = machines[fixed.machine], let network = machine.daemonNetwork else {
                        return false
                    }
                    return network.name == record.name && network.mode == record.mode
                        && machine.network?.macAddress == fixed.macAddress
                }
                return record.addresses.isEmpty ? nil : record
            })
    }

    // `machine` on `network` with `address`, or without a fixed address when it is nil; its address on any other
    // network goes. `library` names the machines whose addresses count. A new record takes the address's /24.
    public func assigning(
        _ address: IPv4Address?, to machine: VirtualMachineID, macAddress: MACAddress, on network: NetworkSpec?,
        library: [MachineConfiguration]
    ) throws(FixedAddressRefusal) -> NetworkRecords {
        var result = NetworkRecords(
            records.compactMap { record in
                var record = record
                record.addresses.removeAll { $0.machine == machine }
                return record.addresses.isEmpty ? nil : record
            })
        guard let address else { return result }
        guard let network, network.isPlain else { throw .needsNamedNetwork }
        guard IPv4Subnet.privateBlocks.contains(where: { $0.contains(address) }) else {
            throw .notPrivate(address)
        }
        let others = result.kept(by: library.filter { $0.id != machine })
        // The machines that left a network hold nothing there, so its subnet is free once no other address holds it.
        var record: NetworkRecord
        if let existing = others.record(named: network.name), existing.mode == network.mode {
            record = existing
            guard record.subnet.contains(address) else {
                throw .outsideSubnet(address, network: network.name, subnet: record.subnet)
            }
        } else {
            let subnet = IPv4Subnet(containing: address, prefixLength: Self.prefixLength)
            if let taken = others.records.first(where: { $0.name != network.name && $0.subnet.overlaps(subnet) }) {
                throw .subnetTaken(subnet, network: taken.name)
            }
            record = NetworkRecord(name: network.name, mode: network.mode, subnet: subnet)
        }
        guard record.subnet.assignable.contains(address) else {
            throw .reservedAddress(address, subnet: record.subnet)
        }
        if let holder = others.record(named: network.name)?.addresses.first(where: { $0.address == address }),
            let name = library.first(where: { $0.id == holder.machine })?.name
        {
            throw .taken(address, network: network.name, machine: name)
        }
        record.addresses.append(FixedAddress(machine: machine, macAddress: macAddress, address: address))
        result.records.removeAll { $0.name == network.name }
        result.records.append(record)
        result.records.sort { $0.name < $1.name }
        return result
    }

    // The names whose spec differs between the two sets.
    public func changed(from earlier: NetworkRecords) -> Set<String> {
        let names = Set(records.map(\.name)).union(earlier.records.map(\.name))
        return names.filter { record(named: $0) != earlier.record(named: $0) }
    }
}

// Why a machine does not get the fixed address asked (ADR-0148 point 8, amended).
public enum FixedAddressRefusal: Error, Codable, Hashable, Sendable, CustomStringConvertible {
    // NAT, or a network a spec file names with its own settings.
    case needsNamedNetwork
    case notPrivate(IPv4Address)
    case outsideSubnet(IPv4Address, network: String, subnet: IPv4Subnet)
    case reservedAddress(IPv4Address, subnet: IPv4Subnet)
    case subnetTaken(IPv4Subnet, network: String)
    // The Mac reaches the subnet through a route of its own, as its local network's, a VPN's or a running network's.
    case subnetRouted(IPv4Subnet, interface: String)
    case taken(IPv4Address, network: String, machine: String)
    // The network runs, with these machines on it, or a spec file's when there are none.
    case networkRuns(network: String, machines: [String])

    public var explanation: Explanation {
        switch self {
        case .needsNamedNetwork:
            Explanation(
                problem: "A fixed address needs a shared or host-only network, not the machine's own NAT.",
                suggestion: "Put the machine on a shared or host-only network with the address.", kind: .wrongInput)
        case .notPrivate(let address):
            Explanation(
                problem: "\(address) is not a private address, and a network on it would hide that part of the "
                    + "internet from this Mac.",
                suggestion: "Use an address in 10.0.0.0/8, 172.16.0.0/12 or 192.168.0.0/16.", kind: .wrongInput)
        case .outsideSubnet(let address, let network, let subnet):
            Explanation(
                problem: "\(address) is outside \(network)'s subnet, \(subnet).",
                suggestion: "Use an address from \(subnet.assignable.lowerBound) to \(subnet.assignable.upperBound).",
                kind: .wrongInput)
        case .reservedAddress(let address, let subnet):
            Explanation(
                problem: "\(address) is the network's own address, this Mac's or the broadcast address of \(subnet).",
                suggestion: "Use an address from \(subnet.assignable.lowerBound) to \(subnet.assignable.upperBound).",
                kind: .wrongInput)
        case .subnetTaken(let subnet, let network):
            Explanation(
                problem: "\(subnet) overlaps the subnet of the network \(network).",
                suggestion: "Use an address in another /24.", kind: .wrongInput)
        case .subnetRouted(let subnet, let interface):
            Explanation(
                problem: "This Mac already reaches \(subnet) through \(interface), and a network on it would hide that "
                    + "from the Mac.",
                suggestion: "Use an address in another /24.", kind: .wrongInput)
        case .taken(let address, let network, let machine):
            Explanation(
                problem: "\(address) is \(machine)'s fixed address on \(network).",
                suggestion: "Use another address, or take \(machine)'s away first.", kind: .wrongInput)
        case .networkRuns(let network, let machines):
            Explanation(
                problem: "\(network) runs"
                    + (machines.isEmpty ? " for a machine from a spec file" : " for \(Self.listed(machines))")
                    + ", and its fixed addresses change only as it is made, once no machine is on it.",
                suggestion: machines.isEmpty
                    ? "Stop that machine, then change the address."
                    : "Stop \(Self.listed(machines)), then change the address.",
                actions: machines.map { .shutDown(machine: $0) }, kind: .temporary)
        }
    }

    public var description: String {
        explanation.description
    }

    private static func listed(_ names: [String]) -> String {
        switch names.count {
        case 0: ""
        case 1: names[0]
        default: names.dropLast().joined(separator: ", ") + " and " + (names.last ?? "")
        }
    }
}
