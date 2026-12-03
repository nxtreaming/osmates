import Foundation

public struct EngineLimits: Codable, Hashable, Sendable {
    public var cpuCounts: ClosedRange<Int>
    public var memorySizes: ClosedRange<UInt64>
    // Whether its machines may run their own hypervisor on this Mac (ADR-0205).
    public var nestedVirtualization: Bool
    // How this Mac's GPU aligns the rows of a linear texture in each format of a Windows guest's surfaces; empty where
    // nobody asked Metal, or it has no GPU (ADR-0193).
    public var linearTextureAlignments: [LinearTextureAlignment]

    public init(
        cpuCounts: ClosedRange<Int>, memorySizes: ClosedRange<UInt64>, nestedVirtualization: Bool = false,
        linearTextureAlignments: [LinearTextureAlignment] = []
    ) {
        self.cpuCounts = cpuCounts
        self.memorySizes = memorySizes
        self.nestedVirtualization = nestedVirtualization
        self.linearTextureAlignments = linearTextureAlignments
    }
}

// What this Mac can give machines: its processors and memory, and what each engine allows.
public struct HostCapacity: Codable, Hashable, Sendable {
    public var processorCount: Int
    public var memorySize: UInt64
    // Virtualization.framework's allowed ranges, which osmatesd reads from it.
    public var virtualization: EngineLimits
    // The engine's: the Mac's processors and memory, since only a worker may ask Hypervisor.framework.
    public var hypervisor: EngineLimits
    // VZVirtualMachine.isSupported, false inside a virtual machine; only the welcome gates on it (ADR-0106).
    public var virtualizationIsSupported: Bool
    // What this Mac's macOS offers machines (ADR-0221).
    public var macOS: HostMacOS

    // Without `hypervisor`, the engine has the Mac's processors and memory, nested virtualization where
    // `engineNestedVirtualization` says, and the GPU's `engineLinearTextureAlignments`.
    public init(
        processorCount: Int, memorySize: UInt64, virtualization: EngineLimits, hypervisor: EngineLimits? = nil,
        engineNestedVirtualization: Bool = false, engineLinearTextureAlignments: [LinearTextureAlignment] = [],
        virtualizationIsSupported: Bool = true, macOS: HostMacOS = .everyFeature
    ) {
        self.processorCount = processorCount
        self.memorySize = memorySize
        self.virtualization = virtualization
        let least = VirtualMachineSpec.minimumMemorySize
        self.hypervisor =
            hypervisor
            ?? EngineLimits(
                cpuCounts: 1...max(processorCount, 1), memorySizes: least...max(memorySize, least),
                nestedVirtualization: engineNestedVirtualization,
                linearTextureAlignments: engineLinearTextureAlignments)
        self.virtualizationIsSupported = virtualizationIsSupported
        self.macOS = macOS
    }

    public static let virtualizationUnavailable = Explanation(
        problem: "This Mac can't run virtual machines.",
        suggestion: "macOS says virtualization isn't available here, as inside a virtual machine.")

    public func limits(for engine: VirtualMachineEngineKind) -> EngineLimits {
        switch engine {
        case .virtualization: virtualization
        case .hypervisor: hypervisor
        }
    }

    // The engine's table (ADR-0187), less what this Mac's macOS or chip lacks.
    public func offers(
        _ capability: MachineCapability, engine: VirtualMachineEngineKind, system: GuestOperatingSystem?
    ) -> Bool {
        guard engine.has(capability, for: system) else { return false }
        if let feature = capability.macOSFeature(engine: engine, system: system), !macOS.has(feature) { return false }
        return capability != .nestedVirtualization || limits(for: engine).nestedVirtualization
    }

    // A guest's memory is reserved when it starts, and one that uses it all pushes the Mac into swap below this; a
    // heuristic of OSMates', not an Apple figure.
    public static let memoryKeptForTheMac: UInt64 = 4 << 30
}
