import Foundation
import OSMatesDomain

// What osmatesd records: requests before and after they are served, sessions, jobs' ends, and the supervisor's
// audited events and its own snapshots in order (ADR-0098 points 2 and 6).
public protocol AuditRecorder: Sendable {
    // An agent, or a program in a guest, waits up to 5 seconds for the trail to open and is refused with
    // `auditUnavailable` when its call cannot be written; anyone else goes on.
    func begin(_ call: AuditCall, by actor: AuditActor, tool: AuditToolCall?) async throws -> AuditTicket?
    func end(_ ticket: AuditTicket?, _ outcome: AuditOutcome, detail: [String: AuditValue]) async
    func session(_ actor: AuditActor, opened: Bool, detail: [String: AuditValue]) async
    func jobEnded(_ status: JobStatus, ticket: AuditTicket?) async
    // Awaited, as a session's record is, so that a recording's close lands before the trail closes (ADR-0101).
    func recording(_ note: RecordingNote) async
    nonisolated func note(_ note: AuditNote)
}

public struct AuditCall: Hashable, Sendable {
    public var op: String
    public var machine: AuditMachine?
    public var detail: [String: AuditValue]
    // False for a request that carries a secret, whose error's text can quote it.
    public var keepsErrorText: Bool
    // The call's ticket goes with the job, whose end is recorded with it.
    public var startsJob: Bool

    public init(
        op: String, machine: AuditMachine? = nil, detail: [String: AuditValue] = [:], keepsErrorText: Bool = true,
        startsJob: Bool = false
    ) {
        self.op = op
        self.machine = machine
        self.detail = detail
        self.keepsErrorText = keepsErrorText
        self.startsJob = startsJob
    }
}

// Names a call to the line its result and its job's end refer to, and carries that line's seq once it is written,
// which an agent's always is before `begin` returns (ADR-0101 point 3).
public struct AuditTicket: Hashable, Sendable {
    public let rawValue: UInt64
    public let seq: UInt64?

    public init(_ rawValue: UInt64, seq: UInt64? = nil) {
        self.rawValue = rawValue
        self.seq = seq
    }
}

// What the supervisor tells the trail, in the order it happened.
public enum AuditNote: Hashable, Sendable {
    // A `created` event carries the machine, for its origin, whether it is ephemeral and its creator.
    case event(VirtualMachineEvent, MachineConfiguration?)
    // A snapshot osmatesd took by itself, and those its retention deleted.
    case snapshot(machine: AuditMachine, snapshot: SnapshotRecord)
    case snapshotsPruned(machine: AuditMachine, snapshots: [SnapshotRecord])
    // A daily export osmatesd ran, refused or could not write (ADR-0196).
    case auditExport(AuditExportRun)
}
