import Foundation
import OSMatesDomain
import Synchronization
import XPC
import vmnet

// A vmnet logical network, made through `VmnetCalls`. The owning process creates it from a `NetworkSpec`; other
// processes rebuild it from that process's serialisation. The network ends when that process releases it or exits
// (ADR-0008). Requires the `com.apple.security.virtualization` entitlement.
public final class VmnetNetwork: @unchecked Sendable {
    // Sendable because a vmnet network object is immutable after creation. This class only reads it
    // (subnet, serialisation) and releases it exactly once, on `releaseQueue`.
    public let reference: vmnet_network_ref
    private let releaseQueue: DispatchQueue
    // Signalled once vmnet's release of this network has run, after its last reference went.
    let released = ReleaseSignal()

    // From a valid `spec`, on the calling thread, which waits for vmnet.
    convenience init(spec: NetworkSpec, releasingOn releaseQueue: DispatchQueue) throws(VmnetError) {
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
        if let mtu = spec.mtu {
            try check(.setMTU, vmnet_network_configuration_set_mtu(configuration, UInt32(mtu)))
        }
        // vmnet takes a subnet by the Mac's address on it, as it reports one it chose; by the network's address no
        // interface starts (ADR-0148).
        if let subnet = spec.subnet {
            var address = in_addr(subnet.hostAddress)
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
        self.init(retained: network, releasingOn: releaseQueue)
    }

    convenience init(serialization: xpc_object_t, releasingOn releaseQueue: DispatchQueue) throws(VmnetError) {
        var status = vmnet_return_t.VMNET_SUCCESS
        guard let network = vmnet_network_create_with_serialization(serialization, &status) else {
            throw VmnetError(operation: .deserialize, status: status)
        }
        self.init(retained: network, releasingOn: releaseQueue)
    }

    // Takes over one retain of `reference`.
    init(retained reference: vmnet_network_ref, releasingOn releaseQueue: DispatchQueue) {
        self.reference = reference
        self.releaseQueue = releaseQueue
    }

    // vmnet's release may wait for its service, and the last reference may go on a Swift concurrency thread (ADR-0148).
    deinit {
        let (reference, signal) = (Released(reference: reference), released)
        releaseQueue.async {
            Self.release(reference.reference)
            signal.signal()
        }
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
        return Self.subnet(reported: UInt32(bigEndian: address.s_addr), mask: UInt32(bigEndian: mask.s_addr))
    }

    // vmnet reports a subnet by the Mac's address on it, as 192.168.64.1 (ADR-0148).
    static func subnet(reported address: UInt32, mask: UInt32) -> IPv4Subnet {
        IPv4Subnet(address: IPv4Address(address & mask), prefixLength: mask.nonzeroBitCount)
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
    // 02:00:00:00:00:00 for every bridge.
    public func hostAddresses(in interfaces: [HostInterfaceRange]) -> (ipv4: IPv4Address, ipv6: IPv6Address?) {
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

// Only the release queue uses it, once.
private struct Released: @unchecked Sendable {
    let reference: vmnet_network_ref
}

// Lets a caller wait for a network's release, which runs on the calls' queue once its last reference went: vmnet takes
// a subnet again only after it (ADR-0078, amended 2026-12-08).
final class ReleaseSignal: Sendable {
    private struct State {
        var done = false
        var waiting: [UUID: CheckedContinuation<Bool, Never>] = [:]
    }

    private let state = Mutex(State())

    func signal() {
        let waiting = state.withLock { state in
            state.done = true
            defer { state.waiting = [:] }
            return state.waiting
        }
        for continuation in waiting.values {
            continuation.resume(returning: true)
        }
    }

    // True once released; false when the caller was cancelled first.
    func wait() async -> Bool {
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let answer = state.withLock { state -> Bool? in
                    if state.done { return true }
                    if Task.isCancelled { return false }
                    state.waiting[id] = continuation
                    return nil
                }
                if let answer {
                    continuation.resume(returning: answer)
                }
            }
        } onCancel: {
            state.withLock { $0.waiting.removeValue(forKey: id) }?.resume(returning: false)
        }
    }

    // True once released within `limit` on `clock`.
    func wait(upTo limit: Duration, on clock: any Clock<Duration>) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask { await self.wait() }
            group.addTask {
                try? await clock.sleep(for: limit)
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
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
