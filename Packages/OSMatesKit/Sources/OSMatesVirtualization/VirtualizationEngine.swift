import OSMatesApplication
import OSMatesDomain
import Virtualization

/// `VirtualMachineEngine` backed by Apple's Virtualization framework, for macOS and Linux guests.
///
/// Machines run on the main queue, so the engine and its machines are isolated to the main actor.
@MainActor
public final class VirtualizationEngine: VirtualMachineEngine {
    /// A network device attachment and the object that must stay alive for as long as the machine uses it,
    /// such as the vmnet network behind a `VZVmnetNetworkDeviceAttachment`.
    public struct NetworkBinding {
        public var attachment: VZNetworkDeviceAttachment
        public var retainedObject: AnyObject?

        public init(attachment: VZNetworkDeviceAttachment, retainedObject: AnyObject? = nil) {
            self.attachment = attachment
            self.retainedObject = retainedObject
        }
    }

    /// Turns a spec's network attachment into a device attachment. The composition root supplies it, because
    /// the network can come from another adapter (vmnet) or another process (the daemon's shared networks).
    public typealias NetworkBinder = @MainActor (NetworkAttachment, NetworkLease?) async throws -> NetworkBinding

    private let bindNetwork: NetworkBinder

    public init(bindNetwork: @escaping NetworkBinder) {
        self.bindNetwork = bindNetwork
    }

    public func makeMachine(for spec: VirtualMachineSpec, sharedNetwork: NetworkLease?) async throws
        -> any RunningMachine
    {
        var binding: NetworkBinding?
        if let network = spec.network {
            binding = try await bindNetwork(network, sharedNetwork)
        }
        let configuration = try VirtualMachineConfigurationBuilder()
            .makeConfiguration(for: spec, networkAttachment: binding?.attachment)
        return VirtualizationMachine(configuration: configuration, retaining: binding?.retainedObject)
    }
}
