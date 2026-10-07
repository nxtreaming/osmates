import AppKit
import Foundation
import OSMatesApplication
import OSMatesDomain

// `VirtualMachineEngine` on Hypervisor.framework, for machines that boot UEFI firmware (ADR-0018).
public struct HypervisorEngine: VirtualMachineEngine {
    // Shows a machine's display in a window, which belongs to the app.
    public typealias DisplayPresenter = @MainActor (NSView, VirtualMachineSpec) -> Void

    private let presentDisplay: DisplayPresenter

    public init(presentDisplay: @escaping DisplayPresenter) {
        self.presentDisplay = presentDisplay
    }

    public func makeMachine(for spec: VirtualMachineSpec, sharedNetwork: NetworkLease?) async throws
        -> any RunningMachine
    {
        guard case .firmware(let boot) = spec.boot else {
            throw HypervisorError.unsupported("boot methods other than firmware")
        }
        let machine = try HypervisorMachine(spec: spec, boot: boot)
        if let ramfb = machine.ramfb {
            await MainActor.run { presentDisplay(FramebufferView(ramfb: ramfb), spec) }
        }
        return machine
    }

    public func installMacOS(for spec: VirtualMachineSpec, progress: @escaping @Sendable (Double) -> Void) async throws
    {
        throw HypervisorError.unsupported("macOS")
    }
}
