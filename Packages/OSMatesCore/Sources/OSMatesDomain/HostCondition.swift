import Foundation

// How short of memory macOS says the Mac is, as dispatch's memory pressure source tells it (ADR-0170).
public enum MemoryPressureLevel: String, Codable, Hashable, Sendable, CaseIterable, Comparable {
    case normal, warning, critical

    public static func < (lhs: Self, rhs: Self) -> Bool {
        allCases.firstIndex(of: lhs) ?? 0 < allCases.firstIndex(of: rhs) ?? 0
    }
}

// How hot macOS says the Mac is, as ProcessInfo's thermal state tells it (ADR-0170).
public enum ThermalLevel: String, Codable, Hashable, Sendable, CaseIterable, Comparable {
    case nominal, fair, serious, critical

    public static func < (lhs: Self, rhs: Self) -> Bool {
        allCases.firstIndex(of: lhs) ?? 0 < allCases.firstIndex(of: rhs) ?? 0
    }
}

// The Mac's memory and heat as osmatesd last heard of them (ADR-0170). macOS tells only changes of memory pressure,
// so the Mac counts as normal until the first.
public struct HostCondition: Hashable, Sendable, CustomStringConvertible {
    public var memory: MemoryPressureLevel
    public var thermal: ThermalLevel

    public init(memory: MemoryPressureLevel = .normal, thermal: ThermalLevel = .nominal) {
        self.memory = memory
        self.thermal = thermal
    }

    public static let calm = HostCondition()

    // A scheduled snapshot waits, up to `HostCondition.longestWait` past its time: it writes a machine's disks, and its
    // memory when the policy asks, which adds heat and pages the guest's memory back in.
    public var holdsScheduledWork: Bool {
        thermal >= .serious || memory == .critical
    }

    public static let longestWait: TimeInterval = 30 * 60

    // Why scheduled work waits, for osmatesd's log.
    public var reason: String? {
        switch (thermal >= .serious, memory == .critical) {
        case (true, true): "the Mac is hot and short of memory"
        case (true, false): "the Mac is hot"
        case (false, true): "the Mac is short of memory"
        case (false, false): nil
        }
    }

    public var description: String {
        "memory pressure \(memory.rawValue), thermal state \(thermal.rawValue)"
    }
}

// A running library machine and the memory it was given, which the Mac's memory notice names (ADR-0170).
public struct MemoryHolder: Codable, Hashable, Sendable {
    public var name: String
    public var memory: UInt64

    public init(name: String, memory: UInt64) {
        self.name = name
        self.memory = memory
    }

    // Largest first, then by name.
    public static func ranked(_ holders: [MemoryHolder]) -> [MemoryHolder] {
        holders.sorted {
            $0.memory != $1.memory
                ? $0.memory > $1.memory : $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }
}
