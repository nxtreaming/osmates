import AppKit
import OSMatesApplication
import OSMatesDomain
import Virtualization

// Machines run on the main queue, so the engine and its machines are isolated to the main actor.
@MainActor
public final class VirtualizationEngine: VirtualMachineEngine {
    public struct NetworkBinding {
        public var attachment: VZNetworkDeviceAttachment
        public var retainedObject: AnyObject?

        public init(attachment: VZNetworkDeviceAttachment, retainedObject: AnyObject? = nil) {
            self.attachment = attachment
            self.retainedObject = retainedObject
        }
    }

    // Supplied by the composition root: the network can come from vmnet or from the daemon.
    public typealias NetworkBinder = @MainActor (NetworkAttachment, NetworkLease?) async throws -> NetworkBinding

    // Supplied by the composition root, because windows belong to the app.
    public typealias DisplayPresenter = @MainActor (NSView, VirtualMachineSpec) -> Void

    // Supplied by the composition root, because the agent's protocol belongs to another adapter (ADR-0016).
    public struct GuestAgentEndpoint: Sendable {
        public var port: UInt32
        public var connect: @Sendable (FileHandle) async throws -> any GuestAgent

        public init(port: UInt32, connect: @escaping @Sendable (FileHandle) async throws -> any GuestAgent) {
            self.port = port
            self.connect = connect
        }
    }

    private let bindNetwork: NetworkBinder
    private let presentDisplay: DisplayPresenter
    private let guestAgent: GuestAgentEndpoint

    public init(
        bindNetwork: @escaping NetworkBinder,
        presentDisplay: @escaping DisplayPresenter,
        guestAgent: GuestAgentEndpoint
    ) {
        self.bindNetwork = bindNetwork
        self.presentDisplay = presentDisplay
        self.guestAgent = guestAgent
    }

    public func makeMachine(for spec: VirtualMachineSpec, sharedNetwork: NetworkLease?) async throws
        -> any RunningMachine
    {
        var networkBinding: (binding: NetworkBinding, rebind: VirtualizationMachine.Rebind)?
        if let network = spec.network {
            let bindNetwork = bindNetwork
            networkBinding = (
                try await bindNetwork(network, sharedNetwork),
                rebind: { lease in try await bindNetwork(network, lease) }
            )
        }
        let configuration = try VirtualMachineConfigurationBuilder()
            .makeConfiguration(for: spec, networkAttachment: networkBinding?.binding.attachment)
        var persistentFiles = spec.disks.filter { !$0.readOnly }.map(\.image)
        if case .uefi(let boot) = spec.boot {
            persistentFiles.append(boot.variableStore)
        }
        let machine = VirtualizationMachine(
            configuration: configuration, network: networkBinding, display: spec.display,
            persistentFiles: persistentFiles, guestAgent: guestAgent)
        if let view = machine.displayView {
            presentDisplay(view, spec)
        }
        return machine
    }
}
