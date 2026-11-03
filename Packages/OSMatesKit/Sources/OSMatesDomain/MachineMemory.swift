import Foundation

// A process's own `phys_footprint` and the ledger's lifetime peak of it (ADR-0149).
public struct ProcessFootprint: Hashable, Sendable {
    public var current: UInt64
    public var peak: UInt64

    public init(current: UInt64, peak: UInt64) {
        self.current = current
        self.peak = peak
    }
}

// Virtualization.framework's process holds the guest's memory, so the budget is the allowance alone (ADR-0149).
public struct MemoryBudget: Codable, Hashable, Sendable {
    // Twice the most measured above the guest's touched memory, rounded up to 256 MiB, at least 512 (ADR-0149).
    public static let engineAllowance: UInt64 = 768 << 20
    public static let virtualizationAllowance: UInt64 = 512 << 20

    public var bytes: UInt64
    public var allowance: UInt64
    public var guestMemory: UInt64
    public var engine: VirtualMachineEngineKind

    public init(for spec: VirtualMachineSpec, allowance: UInt64? = nil) {
        engine = spec.boot.engine
        guestMemory = spec.memorySize
        self.allowance =
            allowance ?? (engine == .hypervisor ? Self.engineAllowance : Self.virtualizationAllowance)
        if engine == .hypervisor {
            let (sum, overflow) = guestMemory.addingReportingOverflow(self.allowance)
            bytes = overflow ? .max : sum
        } else {
            bytes = self.allowance
        }
    }
}

// `isOverBudget` is the watch's state, not this read's comparison (ADR-0149).
public struct MachineMemory: Codable, Hashable, Sendable {
    public var footprint: UInt64
    public var peak: UInt64
    public var budget: MemoryBudget
    public var isOverBudget: Bool

    public init(footprint: UInt64, peak: UInt64, budget: MemoryBudget, isOverBudget: Bool) {
        self.footprint = footprint
        self.peak = peak
        self.budget = budget
        self.isOverBudget = isOverBudget
    }

    // Activity Monitor's units.
    public static func spoken(_ bytes: UInt64) -> String {
        Int64(clamping: bytes).formatted(.byteCount(style: .memory))
    }

    public static let giveItBack = "Shut it down and start it again to give the memory back."

    // A read above the budget that the watch has not told yet says so, without the advice.
    public var text: String {
        "Memory: " + body
    }

    public var noticeBody: String { body }

    // Back under the budget, the watch counts it over until three reads 128 MiB under it (ADR-0149 point 3).
    private var limit: String {
        let budget = Self.spoken(budget.bytes)
        if footprint > self.budget.bytes { return "over its \(budget) budget" }
        return isOverBudget ? "under its \(budget) budget, which it passed" : "within its \(budget) budget"
    }

    private var body: String {
        switch budget.engine {
        case .hypervisor:
            let used = "\(Self.spoken(footprint)) on the Mac, \(limit)"
            guard isOverBudget else { return "\(used); at most \(Self.spoken(peak)) since it started." }
            return "\(used) (the guest's \(Self.spoken(budget.guestMemory)) and \(Self.spoken(budget.allowance)) "
                + "for OSMates). \(Self.giveItBack)"
        case .virtualization:
            let used = "OSMates' process for it takes \(Self.spoken(footprint)), \(limit)"
            guard isOverBudget else {
                return "\(used); Virtualization.framework holds the guest's \(Self.spoken(budget.guestMemory)) in a "
                    + "process of its own, which Activity Monitor lists by the machine's name."
            }
            return "\(used). \(Self.giveItBack)"
        }
    }

    public var eventText: String {
        let taken =
            switch budget.engine {
            case .hypervisor: "it takes \(Self.spoken(footprint)) of the Mac's memory"
            case .virtualization: "OSMates' process for it takes \(Self.spoken(footprint))"
            }
        return isOverBudget ? "\(taken), \(limit)" : "\(taken), back within its \(Self.spoken(budget.bytes)) budget"
    }

    // A guest restart keeps the worker, so only a shut down gives the memory back (ADR-0104 points 1 to 3).
    public func actions(for name: String) -> [RecoveryAction] {
        isOverBudget ? [.shutDown(machine: name)] : []
    }
}

// The way back takes the band, so a worker at its budget does not tell over and back in turn (ADR-0149 point 3).
public struct MemoryWatch: Sendable {
    public static let interval = Duration.seconds(30)
    public static let samplesToTell = 3
    public static let band: UInt64 = 128 << 20

    public enum Change: Hashable, Sendable {
        case over
        case within
    }

    public private(set) var isOver = false
    private var inARow = 0

    public init() {}

    public mutating func take(_ footprint: UInt64?, budget: UInt64) -> Change? {
        guard let footprint else { return nil }
        let floor = budget > Self.band ? budget - Self.band : 0
        let counts = isOver ? footprint <= floor : footprint > budget
        inARow = counts ? inARow + 1 : 0
        guard inARow >= Self.samplesToTell else { return nil }
        inARow = 0
        isOver.toggle()
        return isOver ? .over : .within
    }
}
