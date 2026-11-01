import Foundation

// The agent session that drives a machine: one `osmates mcp` process of one client.
public struct LeaseHolder: Codable, Hashable, Sendable {
    public var session: MachineOwner
    public var clientKey: String
    // The client's names from its signature: claude-code, and “claude-code” by Anthropic PBC as the person sees it
    // everywhere.
    public var name: String
    public var displayName: String

    public init(session: MachineOwner, clientKey: String, name: String, displayName: String) {
        self.session = session
        self.clientKey = clientKey
        self.name = name
        self.displayName = displayName
    }

    public init(_ session: AgentSession) {
        self.init(
            session: session.process, clientKey: session.client.key, name: session.client.name,
            displayName: session.client.displayName)
    }
}

// One session's turn at driving a machine (ADR-0077 point 9).
public struct MachineLease: Codable, Hashable, Sendable {
    public static let defaultMinutes = 30
    public static let minutes = 1...240
    // A lease that starts this soon after the person's input in the window starts paused.
    public static let recentInput: TimeInterval = 30

    public var machine: VirtualMachineID
    public var holder: LeaseHolder
    public var acquiredAt: Date
    public var renewedAt: Date
    public var length: Int
    // Since when the person has it, while they do.
    public var pausedSince: Date?

    public init(
        machine: VirtualMachineID, holder: LeaseHolder, acquiredAt: Date, length: Int = defaultMinutes,
        pausedSince: Date? = nil
    ) {
        self.machine = machine
        self.holder = holder
        self.acquiredAt = acquiredAt
        renewedAt = acquiredAt
        self.length = length
        self.pausedSince = pausedSince
    }

    public var expiresAt: Date { renewedAt.addingTimeInterval(TimeInterval(length * 60)) }
    public var isPaused: Bool { pausedSince != nil }

    // A paused lease never expires: the agent waits for the person (ADR-0077 point 9).
    public func hasExpired(at now: Date) -> Bool {
        !isPaused && now >= expiresAt
    }

    public var summary: String {
        isPaused
            ? "\(holder.displayName) is paused; the person has the machine"
            : "\(holder.displayName) is driving, until \(expiresAt.formatted(.iso8601))"
    }
}

// What the machine's window shows while an agent drives it, and what its worker hands a restarted osmatesd.
public struct ControlState: Codable, Hashable, Sendable {
    public var lease: MachineLease
    // The machine has a snapshot of an agent's session to go back to.
    public var canUndo: Bool
    // A run's throwaway clone whose run ended while the person had it: giving control back deletes it (ADR-0085).
    public var discardsOnReturn: Bool
    // The machine records agents' sessions, which the window says (ADR-0101).
    public var recorded: Bool

    public init(_ lease: MachineLease, canUndo: Bool = false, discardsOnReturn: Bool = false, recorded: Bool = false) {
        self.lease = lease
        self.canUndo = canUndo
        self.discardsOnReturn = discardsOnReturn
        self.recorded = recorded
    }

    public var holder: String { lease.holder.displayName }
    public var isPaused: Bool { lease.isPaused }
}

// What the person does to an agent's lease, from the window, the app or `osmates vm control`.
public enum PersonControl: String, Codable, Hashable, Sendable, CaseIterable {
    case pause
    case resume
    case end
}

public enum LeaseEnd: String, Codable, Hashable, Sendable, CaseIterable {
    case released
    case expired
    case sessionEnded = "session-ended"
    case machineDeleted = "machine-deleted"
    case endedByPerson = "ended-by-person"
    case undone

    public var description: String {
        switch self {
        case .released: "released"
        case .expired: "expired"
        case .sessionEnded: "its session ended"
        case .machineDeleted: "the machine was deleted"
        case .endedByPerson: "the person ended the session"
        case .undone: "the person undid the session"
        }
    }
}

public enum LeaseError: Error, Hashable, Sendable {
    case held(MachineLease)
    case paused(MachineLease)
    case notHeld(VirtualMachineID)
}

extension LeaseError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .held(let lease):
            "\(lease.holder.displayName) drives the machine, until \(lease.expiresAt.formatted(.iso8601))."
        case .paused: "The person has the machine; the agent waits until they resume."
        case .notHeld(let machine): "This session does not hold the lease of \(machine)."
        }
    }
}

public struct EndedLease: Hashable, Sendable {
    public var lease: MachineLease
    public var reason: LeaseEnd

    public init(_ lease: MachineLease, _ reason: LeaseEnd) {
        self.lease = lease
        self.reason = reason
    }
}

// The leases of every machine and their rules, without time or processes of its own: each call says when it is.
public struct LeaseBook: Hashable, Sendable {
    public enum Acquisition: Hashable, Sendable {
        // The session had none on the machine: it starts now.
        case taken(MachineLease)
        case renewed(MachineLease)

        public var lease: MachineLease {
            switch self {
            case .taken(let lease), .renewed(let lease): lease
            }
        }
    }

    public private(set) var leases: [VirtualMachineID: MachineLease] = [:]
    private var lastEnds: [VirtualMachineID: EndedLease] = [:]

    public init() {}

    public func lease(of machine: VirtualMachineID) -> MachineLease? {
        leases[machine]
    }

    // A start that lost its lease reads why, which a later lease leaves as it was (ADR-0074 point 15).
    public func lastEnd(of machine: VirtualMachineID) -> EndedLease? {
        lastEnds[machine]
    }

    public mutating func forgetEnd(of machine: VirtualMachineID) {
        lastEnds[machine] = nil
    }

    private mutating func remove(_ machine: VirtualMachineID, because reason: LeaseEnd) -> MachineLease? {
        guard let lease = leases.removeValue(forKey: machine) else { return nil }
        lastEnds[machine] = EndedLease(lease, reason)
        return lease
    }

    // Takes a free or expired lease, or renews the holder's. Another session's live lease is refused with it, and so is
    // the holder's own while the person has paused it.
    public mutating func acquire(
        _ machine: VirtualMachineID, by holder: LeaseHolder, minutes: Int? = nil, at now: Date
    ) throws(LeaseError) -> Acquisition {
        if var lease = leases[machine], !lease.hasExpired(at: now) {
            guard lease.holder.session == holder.session else { throw .held(lease) }
            guard !lease.isPaused else { throw .paused(lease) }
            lease.renewedAt = now
            if let minutes {
                lease.length = minutes
            }
            leases[machine] = lease
            return .renewed(lease)
        }
        if leases[machine] != nil {
            _ = remove(machine, because: .expired)
        }
        let lease = MachineLease(
            machine: machine, holder: holder, acquiredAt: now, length: minutes ?? MachineLease.defaultMinutes)
        leases[machine] = lease
        return .taken(lease)
    }

    // The holder's own calls keep it alive; a paused lease waits for the person.
    public mutating func renew(_ machine: VirtualMachineID, by session: MachineOwner, at now: Date) {
        guard var lease = leases[machine], lease.holder.session == session, !lease.hasExpired(at: now),
            !lease.isPaused
        else { return }
        lease.renewedAt = now
        leases[machine] = lease
    }

    public mutating func release(_ machine: VirtualMachineID, by session: MachineOwner) throws(LeaseError)
        -> MachineLease
    {
        guard leases[machine]?.holder.session == session, let lease = remove(machine, because: .released) else {
            throw .notHeld(machine)
        }
        return lease
    }

    // The person took the machine; nil when nobody drives it or the person already has it.
    public mutating func pause(_ machine: VirtualMachineID, at now: Date) -> MachineLease? {
        guard var lease = leases[machine], !lease.isPaused else { return nil }
        lease.pausedSince = now
        leases[machine] = lease
        return lease
    }

    // The lease's time starts again from the resume.
    public mutating func resume(_ machine: VirtualMachineID, at now: Date) -> MachineLease? {
        guard var lease = leases[machine], lease.isPaused else { return nil }
        lease.pausedSince = nil
        lease.renewedAt = now
        leases[machine] = lease
        return lease
    }

    // End Session, Undo, a deletion, or a start whose snapshot failed.
    public mutating func end(_ machine: VirtualMachineID, because reason: LeaseEnd) -> MachineLease? {
        remove(machine, because: reason)
    }

    public mutating func expire(at now: Date) -> [MachineLease] {
        let expired = leases.values.filter { $0.hasExpired(at: now) }
        for lease in expired {
            _ = remove(lease.machine, because: .expired)
        }
        return expired
    }

    public mutating func sessionEnded(_ session: MachineOwner) -> [MachineLease] {
        let ended = leases.values.filter { $0.holder.session == session }
        for lease in ended {
            _ = remove(lease.machine, because: .sessionEnded)
        }
        return ended
    }

    // A worker hands a restarted osmatesd the lease it showed; it stays only while its session's process runs.
    public mutating func adopt(_ lease: MachineLease, holderAlive: Bool) -> Bool {
        guard holderAlive, leases[lease.machine] == nil else { return false }
        leases[lease.machine] = lease
        return true
    }

    // A session's first lease of a machine starts with a snapshot, and so does a later one once another session drove
    // the machine in between or the person ended or undid this one, which its latest session snapshot shows.
    public static func needsSnapshot(for holder: LeaseHolder, latest: AgentSessionMark?) -> Bool {
        guard let latest else { return true }
        return latest.session != holder.session || !latest.isLive
    }
}
