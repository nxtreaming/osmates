import AppKit
import Foundation
import OSMatesApplication
import OSMatesDomain

// `VirtualMachineEngine` on Hypervisor.framework, for machines that boot UEFI firmware (ADR-0018).
public struct HypervisorEngine: VirtualMachineEngine {
    // Shows a machine's display in a window, which belongs to the app; the window opens as the sizing says and has no
    // fixed aspect ratio, as the view sizes it (ADR-0044).
    public typealias DisplayPresenter = @MainActor (NSView, VirtualMachineSpec, DisplayWindowSizing) -> Void

    // A machine's link to its network for the whole run, which carries the Ethernet frames of its virtio-net device
    // (ADR-0042). Frames are plain Ethernet, without a virtio header or a frame check sequence.
    public struct NetworkLink: Sendable {
        // The largest frame `read` gives.
        public var maximumFrameSize: Int
        // Sends frames, which it reads only during the call.
        public var write: @Sendable ([UnsafeRawBufferPointer]) -> Void
        // Fills buffers of `maximumFrameSize` bytes with frames that wait, one a buffer, and returns their lengths.
        public var read: @Sendable ([UnsafeMutableRawBufferPointer]) -> [Int]
        // Takes what to call, on a queue of the link's own, while frames wait to be read; nil stops the calls.
        public var onReadable: @Sendable ((@Sendable () -> Void)?) -> Void
        public var stop: @Sendable () -> Void

        public init(
            maximumFrameSize: Int, write: @escaping @Sendable ([UnsafeRawBufferPointer]) -> Void,
            read: @escaping @Sendable ([UnsafeMutableRawBufferPointer]) -> [Int],
            onReadable: @escaping @Sendable ((@Sendable () -> Void)?) -> Void,
            stop: @escaping @Sendable () -> Void
        ) {
            self.maximumFrameSize = maximumFrameSize
            self.write = write
            self.read = read
            self.onReadable = onReadable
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
        if let display = machine.display, let size = spec.display {
            let sizing = DisplayWindowSizing(display: size, system: spec.guestSystem)
            await MainActor.run {
                let view = FramebufferView(display: display, sizing: sizing) { [weak machine] width, height in
                    machine?.windowAsks(width: width, height: height)
                }
                presentDisplay(view, spec, sizing)
            }
        }
        return machine
    }

    public func installMacOS(for spec: VirtualMachineSpec, progress: @escaping @Sendable (Double) -> Void) async throws
    {
        throw HypervisorError.unsupported("macOS")
    }
}
