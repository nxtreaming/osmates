import Foundation
import OSMatesDomain

// What the router, JobQueue and the supervisor tell the recorder of agents' sessions (ADR-0101). Nothing here throws
// or refuses: a recording never stands in an agent's way.
public protocol SessionRecording: Sendable {
    // Before an agent's request that names a machine is served; a screen-changing request of another tool call waits
    // for a pending screen, at most its capture limit.
    func willServe(_ call: RecordedCall) async
    func served(_ seq: UInt64, _ reply: RecordedReply) async
    // A session's lease of a machine began, before the request that took it acts; `screen` is false on a machine that
    // shows none.
    func leaseStarted(_ lease: MachineLease, screen: Bool) async
    func output(_ ticket: AuditTicket, job: JobID, _ stream: GuestOutputStream, _ data: Data) async
    func jobEnded(_ ticket: AuditTicket, _ status: JobStatus) async
    nonisolated func note(_ event: VirtualMachineEvent)
    func sessionEnded(_ session: AgentSessionID) async
    func closeAll(_ reason: RecordingCloseReason) async
}

// An agent's request as the trail wrote its call.
public struct RecordedCall: Hashable, Sendable {
    public var session: AgentSessionID
    public var actor: AuditActor
    public var machine: AuditMachine
    public var seq: UInt64
    public var tool: AuditToolCall?
    public var op: String
    public var changesScreen: Bool
    public var startsJob: Bool
    // The program a job runs, as the trail keeps its path.
    public var program: String?
    public var pointer: [RecordedPointer]
    public var morePointer: Int

    public init(
        session: AgentSessionID, actor: AuditActor, machine: AuditMachine, seq: UInt64, tool: AuditToolCall?,
        op: String, changesScreen: Bool = false, startsJob: Bool = false, program: String? = nil,
        pointer: [RecordedPointer] = [], morePointer: Int = 0
    ) {
        self.session = session
        self.actor = actor
        self.machine = machine
        self.seq = seq
        self.tool = tool
        self.op = op
        self.changesScreen = changesScreen
        self.startsJob = startsJob
        self.program = program
        self.pointer = pointer
        self.morePointer = morePointer
    }

    // The tool call it belongs to: its JSON-RPC id, or the request itself without one.
    public var toolCall: String {
        tool?.call ?? "seq-\(seq)"
    }
}

// What a served request left that a recording keeps.
public enum RecordedReply: Hashable, Sendable {
    case screenshot(Screenshot)
    case tree(AccessibilityTree)
    case ok
    case failed
    // Refused, or a question asked: nothing is kept.
    case refused
}
