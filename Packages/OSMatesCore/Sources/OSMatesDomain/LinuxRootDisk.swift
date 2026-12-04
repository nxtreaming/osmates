import Foundation

// The disk an installer writes: the installation boot has the root disk alone, the first virtio disk on Apple
// Virtualization and the first NVMe namespace on the engine (ADR-0156, ADR-0223).
public struct LinuxRootDisk: Hashable, Sendable {
    public var name: String

    public init(engine: VirtualMachineEngineKind) {
        name = engine == .hypervisor ? "nvme0n1" : "vda"
    }

    public var path: String {
        "/dev/" + name
    }
}
