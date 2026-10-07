import Foundation
import OSMatesApplication
import OSMatesDomain

// `VirtualMachineEngine` on Hypervisor.framework, for machines that boot UEFI firmware (ADR-0018).
public struct HypervisorEngine: VirtualMachineEngine {
    public init() {}

    public func makeMachine(for spec: VirtualMachineSpec, sharedNetwork: NetworkLease?) async throws
        -> any RunningMachine
    {
        guard case .firmware(let boot) = spec.boot else {
            throw HypervisorError.unsupported("boot methods other than firmware")
        }
        return try HypervisorMachine(spec: spec, boot: boot)
    }

    public func installMacOS(for spec: VirtualMachineSpec, progress: @escaping @Sendable (Double) -> Void) async throws
    {
        throw HypervisorError.unsupported("macOS")
    }
}
