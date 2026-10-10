import AppKit
import Foundation
import OSMatesApplication
import OSMatesDomain

// `VirtualMachineEngine` on Hypervisor.framework, for machines that boot UEFI firmware (ADR-0018).
public struct HypervisorEngine: VirtualMachineEngine {
    // Shows a machine's display in a window, which belongs to the app.
    public typealias DisplayPresenter = @MainActor (NSView, VirtualMachineSpec) -> Void

    // A machine's link to a network, which carries the Ethernet frames of its adapter (ADR-0026).
    public struct NetworkLink: Sendable {
        public var send: @Sendable ([Data]) -> Void
        // Takes the receiver of the frames that arrive, which the link calls on a queue of its own.
        public var receive: @Sendable (@escaping @Sendable ([Data]) -> Void) -> Void
        public var stop: @Sendable () -> Void

        public init(
            send: @escaping @Sendable ([Data]) -> Void,
            receive: @escaping @Sendable (@escaping @Sendable ([Data]) -> Void) -> Void,
            stop: @escaping @Sendable () -> Void
        ) {
            self.send = send
            self.receive = receive
            self.stop = stop
        }
    }

    // Supplied by the composition root: the network comes from vmnet, or from the daemon.
    public typealias NetworkBinder = @Sendable (NetworkAttachment, NetworkLease?) async throws -> NetworkLink
    // Speaks the agent's protocol over a connection to the guest's serial port, which another adapter owns.
    public typealias GuestAgentConnector = @Sendable (FileHandle) async throws -> GuestAgentConnection

    private let presentDisplay: DisplayPresenter
    private let bindNetwork: NetworkBinder
    private let connectGuestAgent: GuestAgentConnector

    public init(
        presentDisplay: @escaping DisplayPresenter, bindNetwork: @escaping NetworkBinder,
        connectGuestAgent: @escaping GuestAgentConnector
    ) {
        self.presentDisplay = presentDisplay
        self.bindNetwork = bindNetwork
        self.connectGuestAgent = connectGuestAgent
    }

    public func makeMachine(for spec: VirtualMachineSpec, sharedNetwork: NetworkLease?) async throws
        -> any RunningMachine
    {
        guard case .firmware(let boot) = spec.boot else {
            throw HypervisorError.unsupported("boot methods other than firmware")
        }
        var network: HypervisorMachine.Network?
        if let attachment = spec.network {
            let bindNetwork = bindNetwork
            network = HypervisorMachine.Network(
                link: try await bindNetwork(attachment, sharedNetwork),
                rebind: { lease in try await bindNetwork(attachment, lease) })
        }
        let machine = try HypervisorMachine(
            spec: spec, boot: boot, network: network, connectGuestAgent: connectGuestAgent)
        if let display = machine.display {
            await MainActor.run { presentDisplay(FramebufferView(display: display), spec) }
        }
        return machine
    }

    public func installMacOS(for spec: VirtualMachineSpec, progress: @escaping @Sendable (Double) -> Void) async throws
    {
        throw HypervisorError.unsupported("macOS")
    }
}
