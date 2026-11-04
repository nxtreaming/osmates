import Foundation
import OSMatesDomain
import XPC
import vmnet

// A vmnet logical network, made through `VmnetCalls`. The owning process creates it from a `NetworkSpec`; other
// processes rebuild it from the owner's serialisation, but the network ends when its owner releases it or exits (spike
// S3). Requires the `com.apple.security.virtualization` entitlement.
public final class VmnetNetwork: @unchecked Sendable {
    // Sendable because a vmnet network object is immutable after creation. This class only reads it
    // (subnet, serialisation) and releases it exactly once, in deinit.
    public let reference: vmnet_network_ref

    // From a valid `spec`, on the calling thread, which waits for vmnet.
    init(spec: NetworkSpec) throws(VmnetError) {
        var status = vmnet_return_t.VMNET_SUCCESS
        guard let configuration = vmnet_network_configuration_create(spec.mode.vmnetMode, &status) else {
            throw VmnetError(operation: .createConfiguration, status: status)
        }
        defer { Self.release(configuration) }

        if let externalInterface = spec.externalInterface {
            try check(
                .setExternalInterface,
                vmnet_network_configuration_set_external_interface(configuration, externalInterface))
        }
        if let subnet = spec.subnet {
            var address = in_addr(subnet.address)
            var mask = in_addr(subnet.mask)
            try check(.setSubnet, vmnet_network_configuration_set_ipv4_subnet(configuration, &address, &mask))
        }
        for reservation in spec.dhcpReservations {
            var client = ether_addr_t(reservation.macAddress)
            var address = in_addr(reservation.ipAddress)
            try check(
                .addDHCPReservation,
                vmnet_network_configuration_add_dhcp_reservation(configuration, &client, &address)
            )
        }

        guard let network = vmnet_network_create(configuration, &status) else {
            throw VmnetError(operation: .createNetwork, status: status)
        }
        reference = network
    }

    init(serialization: xpc_object_t) throws(VmnetError) {
        var status = vmnet_return_t.VMNET_SUCCESS
        guard let network = vmnet_network_create_with_serialization(serialization, &status) else {
            throw VmnetError(operation: .deserialize, status: status)
        }
        reference = network
    }

    deinit {
        Self.release(reference)
    }

    // What another process rebuilds the network from.
    public func serialization() throws -> xpc_object_t {
        var status = vmnet_return_t.VMNET_SUCCESS
        guard let serialization = vmnet_network_copy_serialization(reference, &status) else {
            throw VmnetError(operation: .serialize, status: status)
        }
        return serialization
    }

    // Including one the system chose when the spec left it open.
    public var subnet: IPv4Subnet {
        var address = in_addr()
        var mask = in_addr()
        vmnet_network_get_ipv4_subnet(reference, &address, &mask)
        return IPv4Subnet(
            address: IPv4Address(UInt32(bigEndian: address.s_addr)),
            prefixLength: UInt32(bigEndian: mask.s_addr).nonzeroBitCount
        )
    }

    // The ULA prefix vmnet gave the network; nil without one.
    public var ipv6Prefix: IPRange? {
        var prefix = in6_addr()
        var length: UInt8 = 0
        vmnet_network_get_ipv6_prefix(reference, &prefix, &length)
        guard length > 0, let address = IPv6Address(bytes: withUnsafeBytes(of: &prefix) { Array($0) }) else {
            return nil
        }
        return IPRange(address: .ipv6(address), prefixLength: Int(length))
    }

    // The Mac's addresses on the network: the subnet's host address, and an IPv6 one of the prefix on the interface
    // that holds it. The interface's link address is not read: macOS gives a process that is not Apple's
    // 02:00:00:00:00:00 for every bridge (probe P1 (a)).
    public func hostAddresses(in interfaces: [HostInterfaceAddress] = HostInterfaceAddress.current())
        -> (ipv4: IPv4Address, ipv6: IPv6Address?)
    {
        let ipv4 = subnet.hostAddress
        guard let prefix = ipv6Prefix,
            let name = interfaces.first(where: { $0.address == .ipv4(ipv4) })?.interface
        else { return (ipv4, nil) }
        let ipv6 = interfaces.lazy.filter { $0.interface == name }.compactMap { entry -> IPv6Address? in
            guard case .ipv6(let address) = entry.address, prefix.contains(entry.address) else { return nil }
            return address
        }.first
        return (ipv4, ipv6)
    }

    // Balances the +1 reference that vmnet's create functions return, which vmnet exposes as opaque pointers.
    private static func release(_ object: OpaquePointer) {
        Unmanaged<AnyObject>.fromOpaque(UnsafeRawPointer(object)).release()
    }
}

private func check(_ operation: VmnetError.Operation, _ status: vmnet_return_t) throws(VmnetError) {
    guard status == .VMNET_SUCCESS else { throw VmnetError(operation: operation, status: status) }
}

extension NetworkSpec.Mode {
    fileprivate var vmnetMode: vmnet_mode_t {
        switch self {
        case .shared: .VMNET_SHARED_MODE
        case .hostOnly: .VMNET_HOST_MODE
        }
    }
}

extension in_addr {
    fileprivate init(_ address: IPv4Address) {
        self.init(s_addr: address.value.bigEndian)
    }
}

extension ether_addr_t {
    fileprivate init(_ address: MACAddress) {
        let bytes = address.bytes
        self.init(octet: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5]))
    }
}

// An address an interface of the Mac holds, from getifaddrs.
public struct HostInterfaceAddress: Hashable, Sendable {
    public var interface: String
    public var address: IPAddress

    public init(interface: String, address: IPAddress) {
        self.interface = interface
        self.address = address
    }

    public static func current() -> [HostInterfaceAddress] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(list) }
        var found: [HostInterfaceAddress] = []
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let socket = entry.pointee.ifa_addr else { continue }
            let name = String(cString: entry.pointee.ifa_name)
            switch Int32(socket.pointee.sa_family) {
            case AF_INET:
                let address = socket.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
                found.append(
                    HostInterfaceAddress(
                        interface: name, address: .ipv4(IPv4Address(UInt32(bigEndian: address.s_addr)))))
            case AF_INET6:
                var address = socket.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
                if let bytes = IPv6Address(bytes: withUnsafeBytes(of: &address) { Array($0) }) {
                    found.append(HostInterfaceAddress(interface: name, address: .ipv6(bytes)))
                }
            default:
                break
            }
        }
        return found
    }
}
