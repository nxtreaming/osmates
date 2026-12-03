import Foundation

// When osmatesd takes a machine's snapshots by itself, beside an agent session's (ADR-0077 point 10), an update's
// (ADR-0094), a driver set's (ADR-0114) and a macOS update's (ADR-0133), and how many of each origin it keeps, agents'
// included (ADR-0079).
public struct SnapshotPolicy: Codable, Hashable, Sendable {
    public var beforeReverting: Bool
    public var schedule: SnapshotSchedule
    // Automatic snapshots of a running machine save its memory too.
    public var includesMemory: Bool
    // Automatic snapshots kept of each origin.
    public var keep: Int

    public init(beforeReverting: Bool, schedule: SnapshotSchedule, includesMemory: Bool, keep: Int) {
        self.beforeReverting = beforeReverting
        self.schedule = schedule
        self.includesMemory = includesMemory
        self.keep = keep
    }

    public static let standard = SnapshotPolicy(beforeReverting: true, schedule: .never, includesMemory: false, keep: 5)
    // Ephemeral machines and throwaway runs take none.
    public static let none = SnapshotPolicy(beforeReverting: false, schedule: .never, includesMemory: false, keep: 5)

    public static let keepRange = 1...50

    public func validate() throws {
        guard Self.keepRange.contains(keep) else { throw SnapshotPolicyError.keepOutOfRange(keep) }
    }

    // The automatic snapshots retention deletes: of each origin, the oldest beyond `keep`, never a manual or kept one or
    // the newest of an origin. Agent sessions' snapshots follow their own rule (ADR-0077 point 10). The snapshots
    // agents ask for are one kind, whichever client took them (ADR-0079). Programs in the guest's snapshots and the
    // saves before their reverts are kinds of their own, so they never push out the person's or a session's
    // (ADR-0131). `osmates code`'s sessions are a kind too, whose newest `--undo` returns to (ADR-0163). `sparing` counts
    // as kept, as a macOS machine's way back to its version before is (ADR-0133). Each firmware update's snapshot is
    // kept by `keep` too (ADR-0172).
    public func prunable(_ snapshots: [SnapshotRecord], sparing: Set<UUID> = []) -> [SnapshotRecord] {
        SnapshotOrigin.Kind.allCases.flatMap { prunable(snapshots, of: $0, sparing: sparing) }
    }

    public func prunable(_ snapshots: [SnapshotRecord], of kind: SnapshotOrigin.Kind, sparing: Set<UUID> = [])
        -> [SnapshotRecord]
    {
        guard
            [
                .agent, .beforeRevert, .schedule, .beforeUpdate, .beforeDrivers, .guest, .beforeGuestRevert,
                .codeSession, .beforeMacOSUpdate, .beforeFirmwareUpdate,
            ].contains(kind)
        else { return [] }
        let counted = snapshots.filter { $0.origin.kind == kind && !$0.isKept && !sparing.contains($0.id) }
            .sorted { $0.createdAt < $1.createdAt }
        guard counted.count > keep else { return [] }
        return Array(counted.dropLast(max(keep, 1)))
    }
}

// The fields of a policy a change gives, which osmatesd sets on the policy it has, so a field changed elsewhere
// meanwhile stays (ADR-0079).
public struct SnapshotPolicyEdit: Codable, Hashable, Sendable {
    public var beforeReverting: Bool?
    public var schedule: SnapshotSchedule?
    public var includesMemory: Bool?
    public var keep: Int?

    public init(
        beforeReverting: Bool? = nil, schedule: SnapshotSchedule? = nil, includesMemory: Bool? = nil, keep: Int? = nil
    ) {
        self.beforeReverting = beforeReverting
        self.schedule = schedule
        self.includesMemory = includesMemory
        self.keep = keep
    }

    // Every field: the policy as a whole.
    public init(_ policy: SnapshotPolicy) {
        self.init(
            beforeReverting: policy.beforeReverting, schedule: policy.schedule, includesMemory: policy.includesMemory,
            keep: policy.keep)
    }

    public var isEmpty: Bool {
        self == SnapshotPolicyEdit()
    }

    public func applied(to policy: SnapshotPolicy) -> SnapshotPolicy {
        var policy = policy
        beforeReverting.map { policy.beforeReverting = $0 }
        schedule.map { policy.schedule = $0 }
        includesMemory.map { policy.includesMemory = $0 }
        keep.map { policy.keep = $0 }
        return policy
    }

    public func validate() throws {
        if let keep, !SnapshotPolicy.keepRange.contains(keep) { throw SnapshotPolicyError.keepOutOfRange(keep) }
    }
}

// What a revert saves before it puts a snapshot back, which osmatesd, the app, the worker and the CLI all say from
// this one rule (ADR-0079).
public enum SavedBeforeRevert: Codable, Hashable, Sendable {
    // The disks: of a stopped machine, or of one whose policy saves no memory or that is shutting down, which is
    // stopped first, so that work not on its disks is lost.
    case disk(runningWorkIsLost: Bool)
    // The machine as it is, with its memory; one that is starting is waited for.
    case wholeMachine
    // The host holds the guest, as when its disk is full, so the worker takes no snapshot (ADR-0046).
    case nothing(PauseReason)
    // Its policy saves nothing first, or it is temporary.
    case notAsked
}

extension MachineConfiguration {
    // The build that last ran the machine when `build` is another version, whose first start saves it first; nil for
    // a temporary machine (ADR-0094).
    public func buildBefore(_ build: AppBuild?) -> AppBuild? {
        guard !isEphemeral, let build, let lastBuild, lastBuild.version != build.version else { return nil }
        return lastBuild
    }
}

extension ConfiguredMachine {
    public func savedBeforeRevert(state: VirtualMachineState, pauseReason: PauseReason?) -> SavedBeforeRevert {
        guard !isEphemeral, snapshotPolicy.beforeReverting else { return .notAsked }
        switch state {
        case .stopped, .failed, .offline:
            return .disk(runningWorkIsLost: false)
        case .stopping:
            return .disk(runningWorkIsLost: true)
        // A suspended machine's memory is in its bundle, which a snapshot with memory takes (ADR-0064).
        case .starting, .running, .paused, .suspended:
            if state == .paused, let pauseReason, pauseReason != .person {
                return .nothing(pauseReason)
            }
            return snapshotPolicy.includesMemory ? .wholeMachine : .disk(runningWorkIsLost: true)
        }
    }
}

extension SavedBeforeRevert: CustomStringConvertible {
    public var description: String {
        switch self {
        case .disk(runningWorkIsLost: true): "OSMates saves the disk first. Unsaved work in open apps is lost."
        case .disk(runningWorkIsLost: false): "OSMates saves the disk first."
        case .wholeMachine: "OSMates saves the machine as it is first."
        case .nothing(let reason): "OSMates can't save the current state first, because \(reason.cause)."
        case .notAsked: "Nothing is saved first."
        }
    }
}

extension SnapshotPolicyEdit: CustomStringConvertible {
    public var description: String {
        [
            beforeReverting.map { "before reverting \($0 ? "on" : "off")" },
            schedule.map { "every \($0.rawValue)" },
            includesMemory.map { "memory \($0 ? "on" : "off")" },
            keep.map { "keep \($0)" },
        ].compactMap(\.self).joined(separator: ", ")
    }
}

extension SnapshotPolicy: CustomStringConvertible {
    public var description: String {
        [
            "before reverting \(beforeReverting ? "on" : "off")",
            "every \(schedule.rawValue)",
            "memory \(includesMemory ? "on" : "off")",
            "keep \(keep)",
        ].joined(separator: ", ")
    }
}

public enum SnapshotSchedule: String, Codable, Hashable, Sendable, CaseIterable {
    case never, hourly, daily

    public var interval: TimeInterval? {
        switch self {
        case .never: nil
        case .hourly: 60 * 60
        case .daily: 24 * 60 * 60
        }
    }

    // Counted from the newest scheduled snapshot, so that a restart of the machine or of osmatesd does not reset it,
    // or else from when the machine started running.
    public func isDue(lastScheduled: Date?, runningSince: Date, now: Date) -> Bool {
        guard let interval else { return false }
        return now.timeIntervalSince(lastScheduled ?? runningSince) >= interval
    }
}

public enum SnapshotPolicyError: Error, Equatable, Sendable {
    case keepOutOfRange(Int)
}

extension SnapshotPolicyError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .keepOutOfRange(let keep):
            "\(keep) is not a number of snapshots to keep: keep \(SnapshotPolicy.keepRange.lowerBound) to "
                + "\(SnapshotPolicy.keepRange.upperBound) of each kind."
        }
    }
}
