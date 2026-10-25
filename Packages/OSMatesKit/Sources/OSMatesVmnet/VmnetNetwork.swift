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
        for rule in spec.portForwards {
            var guestAddress = in_addr(rule.guestAddress)
            try check(
                .addPortForward,
                vmnet_network_configuration_add_port_forwarding_rule(
                    configuration,
                    rule.transportProtocol.ipProtocol,
                    sa_family_t(AF_INET),
                    rule.guestPort,
                    rule.hostPort,
                    &guestAddress
                )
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

extension PortForward.TransportProtocol {
    fileprivate var ipProtocol: UInt8 {
        switch self {
        case .tcp: UInt8(IPPROTO_TCP)
        case .udp: UInt8(IPPROTO_UDP)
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
