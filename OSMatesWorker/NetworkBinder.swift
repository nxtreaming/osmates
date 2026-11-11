import OSMatesApplication
import OSMatesDomain
import OSMatesEgress
import OSMatesHypervisor
import OSMatesPlatform
import OSMatesVirtualization
import OSMatesVmnet
import OSMatesXPC
import Virtualization
import os

// Gives both engines their network from the vmnet, egress, platform and XPC adapters, which neither may import
// (ADR-0004). Every vmnet call goes through VmnetCalls, and one that fails or does not answer is a NetworkSetupError
// naming its step (ADR-0078). The worker's one filter sits between every engine link and its vmnet interface, and
// between a filtered Virtualization.framework run's file handle and its interface (ADR-0086); a link through it is
// made only after a read of the Mac's addresses, which the filter then follows for the run (ADR-0153). A network of
// the worker's own is made for the Mac's uplink at that moment, and again for a new one (ADR-0078 point 12, amended).
struct NetworkBinder {
    enum Failure: Error, CustomStringConvertible {
        case missingSharedNetwork(String)

        var description: String {
            switch self {
            case .missingSharedNetwork(let name):
                "osmatesd did not send the network \"\(name)\"."
            }
        }
    }

    let coordinator: XPCWorkerCoordinator
    let filter: EgressFilter
    let hostAddresses: HostAddressMonitor
    let hostNetwork: any HostNetwork
    private let runNetworks = RunNetworkSpecs()
    nonisolated private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "worker")

    init(
        coordinator: XPCWorkerCoordinator, filter: EgressFilter, hostAddresses: HostAddressMonitor,
        hostNetwork: any HostNetwork
    ) {
        self.coordinator = coordinator
        self.filter = filter
        self.hostAddresses = hostAddresses
        self.hostNetwork = hostNetwork
    }

    // A direct run takes the attachment of a shared-mode network of its own for NAT, or of the shared or host-only
    // network osmatesd keeps; a filtered one a file handle through the filter to an interface without offloads, on
    // that network (ADR-0148). The framework's NAT takes no external interface, so it can follow no VPN.
    @MainActor
    func bind(
        _ attachment: NetworkAttachment, lease: NetworkLease?, system: GuestOperatingSystem?, path: EgressPath
    ) async throws -> VirtualizationEngine.NetworkBinding {
        let uplink = hostNetwork.uplink()
        if path == .filtered {
            return try await relay(
                on: try await network(for: attachment, lease: lease, uplink: uplink, carriesMTU: false),
                for: attachment)
        }
        return binding(for: try await network(for: attachment, lease: lease, uplink: uplink, carriesMTU: true))
    }

    // For the Hypervisor.framework engine, whose virtio-net device exchanges frames with the filter's port in front of
    // an interface on the network (ADR-0042, ADR-0086). Its NAT network is a shared-mode vmnet network of the
    // machine's own. A join starts a new interface and port on the run's network, so the filter keeps the guest's
    // lease, and takes another network only for a new lease of osmatesd's, a new uplink of the Mac's, or when that one
    // starts no interface.
    func link(_ attachment: NetworkAttachment, lease: NetworkLease?) async throws -> HypervisorEngine.NetworkBinding {
        let networks = JoinedNetwork<VmnetNetwork>(
            make: { [self] lease, uplink in
                try await network(for: attachment, lease: lease, uplink: uplink, carriesMTU: false)
            },
            refused: { error in
                Self.logger.notice(
                    "The run's network started no new interface (\(String(describing: error), privacy: .public)); joining a new one"
                )
            })
        let join: @Sendable (NetworkLease?) async throws -> HypervisorEngine.NetworkLink = { [self] lease in
            try await link(attachment, on: networks, lease: lease)
        }
        return HypervisorEngine.NetworkBinding(link: try await join(lease), rejoin: join)
    }

    private func link(_ attachment: NetworkAttachment, on networks: JoinedNetwork<VmnetNetwork>, lease: NetworkLease?)
        async throws -> HypervisorEngine.NetworkLink
    {
        // A network of the worker's own has no lease to change.
        let lease: NetworkLease? = if case .vmnet(_, .daemon, _) = attachment { lease } else { nil }
        let uplink = NetworkBinder.followsUplink(attachment) ? hostNetwork.uplink() : .default
        let (network, interface) = try await networks.join(lease: lease, uplink: uplink) { network in
            try await Self.interface(on: network, offloads: .checksumAndSegmentation)
        }
        let addresses: HostAddressRead
        do {
            addresses = try Self.readHostAddresses(hostAddresses, filter: filter)
        } catch {
            interface.stop()
            throw error
        }
        let made = filter.port(
            network: Self.filterNetwork(network, for: attachment, hostRead: addresses),
            upstream: Self.link(interface))
        made.activate()
        let port = made.link
        return HypervisorEngine.NetworkLink(
            maximumFrameSize: port.maximumFrameSize, write: port.write, read: port.read, onReadable: port.onReadable,
            stop: port.stop)
    }

    // A link whose MTU the network sets is a direct Virtualization.framework run's; an engine's device and a filtered
    // run's file handle stay at 1500, and the filter clamps TCP to the route's MTU (ADR-0086).
    private func network(
        for attachment: NetworkAttachment, lease: NetworkLease?, uplink: NetworkUplink, carriesMTU: Bool
    ) async throws -> VmnetNetwork {
        let own: NetworkSpec
        switch attachment {
        case .nat: own = NetworkSpec(name: "nat")
        case .vmnet(let spec, .worker, _): own = spec
        case .vmnet(let spec, .daemon, _): return try await sharedNetwork(spec, lease: lease)
        }
        return try await Self.network(runNetworks.spec(own, for: uplink, carriesMTU: carriesMTU))
    }

    private static func followsUplink(_ attachment: NetworkAttachment) -> Bool {
        switch attachment {
        case .nat: true
        case .vmnet(let spec, .worker, _): spec.followsUplink
        case .vmnet(_, .daemon, _): false
        }
    }

    // A file handle on one end of a datagram socket pair, MTU 1500, whose pumps move frames through a port of the
    // filter to an interface without offloads; a restore's cycle builds a new set on the same network. A set's port
    // takes over the filter once the machine's network link puts its attachment on the device.
    @MainActor
    private func relay(on network: VmnetNetwork, for attachment: NetworkAttachment) async throws
        -> VirtualizationEngine.NetworkBinding
    {
        let first = try await Self.relayParts(
            on: network, for: attachment, filter: filter, hostAddresses: hostAddresses)
        let (filter, hostAddresses) = (filter, hostAddresses)
        return VirtualizationEngine.NetworkBinding(
            attachment: first.attachment, retainedObject: first,
            reattach: {
                guard
                    let parts = try? await Self.relayParts(
                        on: network, for: attachment, filter: filter, hostAddresses: hostAddresses)
                else {
                    return nil
                }
                return (parts.attachment, parts)
            }, cyclesOnRestore: true)
    }

    @MainActor
    private static func relayParts(
        on network: VmnetNetwork, for attachment: NetworkAttachment, filter: EgressFilter,
        hostAddresses: HostAddressMonitor
    ) async throws -> RelayParts {
        let interface = try await interface(on: network, offloads: .none)
        let addresses: HostAddressRead
        do {
            addresses = try readHostAddresses(hostAddresses, filter: filter)
        } catch {
            interface.stop()
            throw error
        }
        let made = filter.port(
            network: filterNetwork(network, for: attachment, hostRead: addresses), upstream: link(interface))
        let port = made.link
        let pair: FrameSocketPair
        do {
            pair = try FrameSocketPair()
        } catch {
            port.stop()
            throw NetworkSetupError(
                HostNetworkProblem(
                    step: .startInterface,
                    cause: .socket(code: error.code.rawValue, meaning: String(cString: strerror(error.code.rawValue)))))
        }
        pair.start(
            FrameSocketPair.Link(
                maximumFrameSize: port.maximumFrameSize, write: port.write, read: port.read,
                onReadable: port.onReadable))
        let fileHandle = VZFileHandleNetworkDeviceAttachment(fileHandle: pair.guestEnd)
        fileHandle.maximumTransmissionUnit = 1500
        return RelayParts(attachment: fileHandle, pair: pair, port: port, activate: made.activate, network: network)
    }

    // Read after the interface starts, so the bridge is among the Mac's addresses.
    private static func readHostAddresses(_ monitor: HostAddressMonitor, filter: EgressFilter) throws
        -> HostAddressRead
    {
        do throws(HostAddressReadError) {
            let addresses = try monitor.snapshot()
            monitor.start { [weak filter] in filter?.updateHostAddresses($0) }
            return addresses
        } catch {
            throw NetworkSetupError(
                HostNetworkProblem(step: .readHostAddresses, cause: .socket(code: error.code, meaning: error.meaning)))
        }
    }

    private static func filterNetwork(
        _ network: VmnetNetwork, for attachment: NetworkAttachment, hostRead: HostAddressRead
    ) -> EgressFilter.Network {
        let addresses = network.hostAddresses(in: hostRead.interfaces)
        let mode: NetworkSpec.Mode
        switch attachment {
        case .nat: mode = .shared
        case .vmnet(let spec, _, _): mode = spec.mode
        }
        return EgressFilter.Network(
            guestMAC: attachment.macAddress, gateway: addresses.ipv4, subnet: network.subnet,
            gatewayIPv6: addresses.ipv6, ipv6Prefix: network.ipv6Prefix, mode: mode, hostRead: hostRead,
            identity: network)
    }

    private static func link(_ interface: VmnetInterface) -> FrameLink {
        FrameLink(
            maximumFrameSize: interface.maximumFrameSize, write: interface.write, read: interface.read(into:),
            onReadable: interface.onReadable, stop: interface.stop)
    }

    private static func interface(on network: VmnetNetwork, offloads: VmnetInterface.Offloads) async throws
        -> VmnetInterface
    {
        do throws(VmnetError) {
            return try await VmnetCalls.process.interface(on: network, offloads: offloads)
        } catch {
            throw NetworkSetupError(error.problem(at: .startInterface))
        }
    }

    private static func network(_ spec: NetworkSpec) async throws -> VmnetNetwork {
        do throws(VmnetError) {
            return try await VmnetCalls.process.network(spec)
        } catch {
            throw NetworkSetupError(error.problem(at: .createNetwork))
        }
    }

    private func sharedNetwork(_ spec: NetworkSpec, lease: NetworkLease?) async throws -> VmnetNetwork {
        guard let lease, let object = coordinator.networkObject(for: lease) else {
            throw Failure.missingSharedNetwork(spec.name)
        }
        do throws(VmnetError) {
            return try await VmnetCalls.process.network(serialization: object.object)
        } catch {
            throw NetworkSetupError(error.problem(at: .rebuildNetwork))
        }
    }

    @MainActor
    private func binding(for network: VmnetNetwork) -> VirtualizationEngine.NetworkBinding {
        VirtualizationEngine.NetworkBinding(
            attachment: VZVmnetNetworkDeviceAttachment(network: network.reference),
            retainedObject: network,
            reattach: { (VZVmnetNetworkDeviceAttachment(network: network.reference), network) },
            cyclesOnRestore: true
        )
    }
}

// What keeps a filtered run's attachment working; letting it go stops the pumps, then the port and its interface.
final class RelayParts: NetworkAttachmentKeeper {
    let attachment: VZFileHandleNetworkDeviceAttachment
    private let pair: FrameSocketPair
    private let port: FrameLink
    private let activate: @Sendable () -> Void
    private let network: VmnetNetwork

    init(
        attachment: VZFileHandleNetworkDeviceAttachment, pair: FrameSocketPair, port: FrameLink,
        activate: @escaping @Sendable () -> Void, network: VmnetNetwork
    ) {
        self.attachment = attachment
        self.pair = pair
        self.port = port
        self.activate = activate
        self.network = network
    }

    func attached() {
        activate()
    }

    deinit {
        pair.stop()
        port.stop()
    }
}
