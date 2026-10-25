import OSMatesApplication
import OSMatesDomain
import OSMatesHypervisor
import OSMatesVirtualization
import OSMatesVmnet
import OSMatesXPC
import Virtualization

// Gives both engines their network from the vmnet and XPC adapters, which neither may import (ADR-0004). Every vmnet
// call goes through VmnetCalls, and one that fails or does not answer is a NetworkSetupError naming its step
// (ADR-0078).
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

    // A machine on NAT takes the framework's NAT or a network of its worker's own, as its guest's probe results say.
    @MainActor
    func bind(
        _ attachment: NetworkAttachment, lease: NetworkLease?, system: GuestOperatingSystem?
    ) async throws -> VirtualizationEngine.NetworkBinding {
        switch attachment {
        case .nat:
            switch VirtualizationNAT.path(for: system) {
            case .framework:
                return VirtualizationEngine.NetworkBinding(
                    attachment: VZNATNetworkDeviceAttachment(), diagnose: Self.askTheSharingService)
            case .workerNetwork:
                return binding(for: try await Self.network(NetworkSpec(name: "nat")))
            }
        case .vmnet(let spec, .worker, _):
            return binding(for: try await Self.network(spec))
        case .vmnet(let spec, .daemon, _):
            return binding(for: try await sharedNetwork(spec, lease: lease))
        }
    }

    // For the Hypervisor.framework engine, whose virtio-net device exchanges frames with an interface on the network,
    // one for the machine's whole run (ADR-0042). Its NAT network is a shared-mode vmnet network of the machine's own.
    func link(_ attachment: NetworkAttachment, lease: NetworkLease?) async throws -> HypervisorEngine.NetworkLink {
        let network: VmnetNetwork
        switch attachment {
        case .nat:
            network = try await Self.network(NetworkSpec(name: "nat"))
        case .vmnet(let spec, .worker, _):
            network = try await Self.network(spec)
        case .vmnet(let spec, .daemon, _):
            network = try await sharedNetwork(spec, lease: lease)
        }
        let interface: VmnetInterface
        do throws(VmnetError) {
            interface = try await VmnetCalls.process.interface(on: network)
        } catch {
            throw NetworkSetupError(error.problem(at: .startInterface))
        }
        return HypervisorEngine.NetworkLink(
            maximumFrameSize: interface.maximumFrameSize, write: interface.write, read: interface.read(into:),
            onReadable: interface.onReadable, stop: interface.stop)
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

    // The framework's NAT says nothing when it does not start; a network of vmnet's, made and let go at once, says
    // whether the network sharing service answers.
    private static let askTheSharingService: @Sendable () async -> HostNetworkProblem? = {
        do throws(VmnetError) {
            _ = try await VmnetCalls.process.network(NetworkSpec(name: "check"))
            return nil
        } catch {
            return error.problem(at: .createNetwork)
        }
    }

    @MainActor
    private func binding(for network: VmnetNetwork) -> VirtualizationEngine.NetworkBinding {
        VirtualizationEngine.NetworkBinding(
            attachment: VZVmnetNetworkDeviceAttachment(network: network.reference),
            retainedObject: network,
            reattach: { VZVmnetNetworkDeviceAttachment(network: network.reference) }
        )
    }
}
