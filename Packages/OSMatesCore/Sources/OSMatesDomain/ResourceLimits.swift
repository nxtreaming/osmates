import Foundation

// What a system needs at least: Windows' own minimums, OSMates' floor for its cloud images, or the restore image
// a macOS machine was installed from (ADR-0079). Apple calls running macOS below its image's minimums undefined
// behaviour.
public struct MachineRequirements: Codable, Hashable, Sendable {
    public var cpuCount: Int
    public var memorySize: UInt64

    public init(cpuCount: Int, memorySize: UInt64) {
        self.cpuCount = cpuCount
        self.memorySize = memorySize
    }

    public init(_ image: RestoreImage) {
        self.init(cpuCount: image.minimumCPUCount, memorySize: image.minimumMemorySize)
    }

    public static let windows = MachineRequirements(
        cpuCount: WindowsInstallation.minimumCPUCount, memorySize: WindowsInstallation.minimumMemorySize)
    public static let linux = MachineRequirements(cpuCount: 1, memorySize: 512 << 20)

    // A macOS machine without a record has none.
    public static func of(_ system: GuestOperatingSystem, recorded: MachineRequirements?) -> MachineRequirements? {
        switch system {
        case .windows: .windows
        case .macOS: recorded
        case .linux, .freeBSD: .linux
        }
    }
}

// The processors and memory a machine may have on this Mac: within the host's, its engine's and its system's
// (ADR-0079). Memory goes in whole MiB. Nested virtualization where its engine offers it here (ADR-0205), the GPU's
// row alignment a Windows machine's 3D needs (ADR-0193), and what this Mac's macOS offers (ADR-0221).
public struct ResourceLimits: Codable, Hashable, Sendable {
    public var cpuCounts: ClosedRange<Int>
    public var memorySizes: ClosedRange<UInt64>
    // This Mac's, for the person.
    public var hostProcessors: Int
    public var hostMemory: UInt64
    public var nestedVirtualization: Bool
    public var linearTextureAlignments: [LinearTextureAlignment]
    public var macOS: HostMacOS

    public init(
        cpuCounts: ClosedRange<Int>, memorySizes: ClosedRange<UInt64>, hostProcessors: Int, hostMemory: UInt64,
        nestedVirtualization: Bool = false, linearTextureAlignments: [LinearTextureAlignment] = [],
        macOS: HostMacOS = .everyFeature
    ) {
        self.cpuCounts = cpuCounts
        self.memorySizes = memorySizes
        self.hostProcessors = hostProcessors
        self.hostMemory = hostMemory
        self.nestedVirtualization = nestedVirtualization
        self.linearTextureAlignments = linearTextureAlignments
        self.macOS = macOS
    }

    // Why this Mac's engine runs a Windows machine with 3D on the 2D GPU; nil where its GPU draws the guest's surfaces.
    public var windowsAcceleratedGraphicsRefusal: AcceleratedGraphicsError? {
        AcceleratedGraphicsError.windowsSurfaces(linearTextureAlignments)
    }

    public static let mebibyte: UInt64 = 1 << 20

    // A setting this Mac's macOS does not offer the machine's engine (ADR-0221).
    public func lacks(_ capability: MachineCapability, on spec: VirtualMachineSpec) -> Bool {
        guard let feature = capability.macOSFeature(engine: spec.boot.engine, system: spec.guestSystem) else {
            return false
        }
        return !macOS.has(feature)
    }

    public init(host: HostCapacity, engine: VirtualMachineEngineKind, requirements: MachineRequirements?) {
        let limits = host.limits(for: engine)
        let mostCPUs = max(min(limits.cpuCounts.upperBound, host.processorCount), 1)
        let leastCPUs = min(max(limits.cpuCounts.lowerBound, requirements?.cpuCount ?? 1), mostCPUs)
        let mostMemory = max(
            min(limits.memorySizes.upperBound, host.memorySize) / Self.mebibyte * Self.mebibyte,
            VirtualMachineSpec.minimumMemorySize)
        let leastMemory = min(
            Self.roundedUp(
                max(limits.memorySizes.lowerBound, requirements?.memorySize ?? 0, VirtualMachineSpec.minimumMemorySize)),
            mostMemory)
        self.init(
            cpuCounts: leastCPUs...mostCPUs, memorySizes: leastMemory...mostMemory, hostProcessors: host.processorCount,
            hostMemory: host.memorySize, nestedVirtualization: limits.nestedVirtualization,
            linearTextureAlignments: limits.linearTextureAlignments, macOS: host.macOS)
    }

    public init(of machine: MachineConfiguration, host: HostCapacity) {
        self.init(
            host: host, engine: machine.engine,
            requirements: MachineRequirements.of(machine.operatingSystem, recorded: machine.requirements))
    }

    // A new machine's: the template's minimums, raised by the restore image's for macOS.
    public init(of template: MachineTemplate, restoreImage: RestoreImage? = nil, host: HostCapacity) {
        var requirements = MachineRequirements(
            cpuCount: template.minimums.cpuCount, memorySize: template.minimums.memorySize)
        if let restoreImage {
            requirements.cpuCount = max(requirements.cpuCount, restoreImage.minimumCPUCount)
            requirements.memorySize = max(requirements.memorySize, restoreImage.minimumMemorySize)
        }
        self.init(host: host, engine: template.engine, requirements: requirements)
    }

    public func check(cpuCount: Int) throws {
        guard cpuCounts.contains(cpuCount) else { throw ResourceLimitsError.cpuCount(cpuCount, allowed: cpuCounts) }
    }

    public func check(memorySize: UInt64) throws {
        guard memorySize % Self.mebibyte == 0 else { throw ResourceLimitsError.memoryNotInMebibytes(memorySize) }
        guard memorySizes.contains(memorySize) else {
            throw ResourceLimitsError.memorySize(memorySize, allowed: memorySizes)
        }
    }

    public func check(cpuCount: Int, memorySize: UInt64) throws {
        try check(cpuCount: cpuCount)
        try check(memorySize: memorySize)
    }

    private static func roundedUp(_ size: UInt64) -> UInt64 {
        (size + mebibyte - 1) / mebibyte * mebibyte
    }
}

public enum ResourceLimitsError: Error, Equatable, Sendable {
    case cpuCount(Int, allowed: ClosedRange<Int>)
    case memorySize(UInt64, allowed: ClosedRange<UInt64>)
    case memoryNotInMebibytes(UInt64)
}

extension ResourceLimitsError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .cpuCount(let count, let allowed):
            "\(count) processors is outside what this machine may have on this Mac: "
                + "\(allowed.lowerBound) to \(allowed.upperBound)."
        case .memorySize(let size, let allowed):
            "\(Self.size(size)) of memory is outside what this machine may have on this Mac: "
                + "\(Self.size(allowed.lowerBound)) to \(Self.size(allowed.upperBound))."
        case .memoryNotInMebibytes(let size):
            "\(size) bytes of memory is not a whole number of MiB."
        }
    }

    static func size(_ bytes: UInt64) -> String {
        let gibibytes = Double(bytes) / Double(1 << 30)
        if gibibytes >= 1 {
            return gibibytes == gibibytes.rounded() ? "\(Int(gibibytes)) GiB" : String(format: "%.2f GiB", gibibytes)
        }
        return "\(bytes >> 20) MiB"
    }
}
