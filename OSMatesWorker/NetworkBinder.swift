import OSMatesApplication
import OSMatesDomain
import OSMatesHypervisor
import OSMatesVirtualization
import OSMatesVmnet
import OSMatesXPC
import Virtualization

// Gives both engines their network from the vmnet and XPC adapters, which neither may import (ADR-0004).
struct NetworkBinder {
    enum Failure: Error, CustomStringConvertible {
        case missingSharedNetwork(String)

        var description: String {
            switch self {
            case .missingSharedNetwork(let name):
                "osmatesd did not send the shared network \"\(name)\"."
            }
        }
    }

    let coordinator: XPCWorkerCoordinator

    @MainActor
    func bind(_ attachment: NetworkAttachment, lease: NetworkLease?) async throws -> VirtualizationEngine.NetworkBinding
    {
        switch attachment {
        case .nat:
            return VirtualizationEngine.NetworkBinding(attachment: VZNATNetworkDeviceAttachment())
        case .vmnet(let spec, .worker, _):
            return binding(for: try VmnetNetwork(spec: spec))
        case .vmnet(let spec, .daemon, _):
            guard let lease, let object = coordinator.networkObject(for: lease) else {
                throw Failure.missingSharedNetwork(spec.name)
            }
            return binding(for: try VmnetNetwork(serialization: object.object))
        }
    }

    // For the Hypervisor.framework engine, whose virtio-net device exchanges frames with an interface on the network,
    // one for the machine's whole run (ADR-0042). Its NAT network is a shared-mode vmnet network of the machine's own.
    func link(_ attachment: NetworkAttachment, lease: NetworkLease?) async throws -> HypervisorEngine.NetworkLink {
        let network: VmnetNetwork
        switch attachment {
        case .nat:
            network = try VmnetNetwork(spec: NetworkSpec(name: "nat"))
        case .vmnet(let spec, .worker, _):
            network = try VmnetNetwork(spec: spec)
        case .vmnet(let spec, .daemon, _):
            guard let lease, let object = coordinator.networkObject(for: lease) else {
                throw Failure.missingSharedNetwork(spec.name)
            }
            network = try VmnetNetwork(serialization: object.object)
        }
        let interface = try VmnetInterface(network: network)
        return HypervisorEngine.NetworkLink(
            maximumFrameSize: interface.maximumFrameSize, write: interface.write, read: interface.read(into:),
            onReadable: interface.onReadable, stop: interface.stop)
    }

    @MainActor
    private func binding(for network: VmnetNetwork) -> VirtualizationEngine.NetworkBinding {
        VirtualizationEngine.NetworkBinding(
            attachment: VZVmnetNetworkDeviceAttachment(network: network.reference),
            retainedObject: network
        )
    }
}
