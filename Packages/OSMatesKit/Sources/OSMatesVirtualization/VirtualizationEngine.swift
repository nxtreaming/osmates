import AppKit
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

    /// Shows a machine's display, a `VZVirtualMachineView`, in a window. The composition root supplies it, because
    /// windows belong to the app. The machine captures the display from that window and sends input to the view.
    public typealias DisplayPresenter = @MainActor (NSView, VirtualMachineSpec) -> Void

    private let bindNetwork: NetworkBinder
    private let presentDisplay: DisplayPresenter

    public init(bindNetwork: @escaping NetworkBinder, presentDisplay: @escaping DisplayPresenter) {
        self.bindNetwork = bindNetwork
        self.presentDisplay = presentDisplay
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
        // What a snapshot copies: the files the guest writes to (ADR-0013).
        var persistentFiles = spec.disks.filter { !$0.readOnly }.map(\.image)
        if case .uefi(let boot) = spec.boot {
            persistentFiles.append(boot.variableStore)
        }
        let machine = VirtualizationMachine(
            configuration: configuration, network: networkBinding, display: spec.display,
            persistentFiles: persistentFiles)
        if let view = machine.displayView {
            presentDisplay(view, spec)
        }
        return machine
    }
}
