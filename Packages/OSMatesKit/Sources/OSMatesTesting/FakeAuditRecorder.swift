import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// What the code under test asked the trail to record, in order; it can refuse agents as a trail that cannot write.
public final class FakeAuditRecorder: AuditRecorder, Sendable {
    public enum Entry: Sendable, Equatable {
        case call(AuditCall, by: AuditActor, tool: AuditToolCall?, ticket: AuditTicket)
        case result(AuditTicket?, AuditOutcome, detail: [String: AuditValue])
        case session(AuditActor, opened: Bool, detail: [String: AuditValue])
        case jobEnded(JobStatus, ticket: AuditTicket?)
        case recording(RecordingNote)
        case note(AuditNote)
    }

    private let state = Mutex<(entries: [Entry], tickets: UInt64, refusing: String?, recordingDelay: Duration)>(
        ([], 0, nil, .zero))

    public init() {}

    public var entries: [Entry] {
        state.withLock { $0.entries }
    }

    public var calls: [(call: AuditCall, by: AuditActor, tool: AuditToolCall?)] {
        entries.compactMap { if case .call(let call, let by, let tool, _) = $0 { (call, by, tool) } else { nil } }
    }

    public var results: [AuditOutcome] {
        entries.compactMap { if case .result(_, let outcome, _) = $0 { outcome } else { nil } }
    }

    public var notes: [AuditNote] {
        entries.compactMap { if case .note(let note) = $0 { note } else { nil } }
    }

    public var recordings: [RecordingNote] {
        entries.compactMap { if case .recording(let note) = $0 { note } else { nil } }
    }

    // The clock its delays pass on, which tests move.
    public var clock: any Clock<Duration> {
        get { delayClock.withLock { $0 } }
        set { delayClock.withLock { $0 = newValue } }
    }

    private let delayClock = Mutex<any Clock<Duration>>(ContinuousClock())

    // Each recording's record waits this long first, as a trail that syncs its file.
    public func delayRecordings(_ delay: Duration) {
        state.withLock { $0.recordingDelay = delay }
    }

    // Agents' calls are refused with this reason, as when the trail cannot write; nil records them again.
    public func refuseAgents(_ reason: String?) {
        state.withLock { $0.refusing = reason }
    }

    public func begin(_ call: AuditCall, by actor: AuditActor, tool: AuditToolCall?) async throws -> AuditTicket? {
        try state.withLock { state in
            if actor.kind == .agent || actor.kind == .guest, let reason = state.refusing {
                throw ServiceError.auditUnavailable(reason)
            }
            state.tickets += 1
            // A ticket's seq, as the trail numbers each call it writes.
            let ticket = AuditTicket(state.tickets, seq: 100 + state.tickets)
            state.entries.append(.call(call, by: actor, tool: tool, ticket: ticket))
            return ticket
        }
    }

    public func end(_ ticket: AuditTicket?, _ outcome: AuditOutcome, detail: [String: AuditValue]) async {
        state.withLock { $0.entries.append(.result(ticket, outcome, detail: detail)) }
    }

    public func session(_ actor: AuditActor, opened: Bool, detail: [String: AuditValue]) async {
        state.withLock { $0.entries.append(.session(actor, opened: opened, detail: detail)) }
    }

    public func jobEnded(_ status: JobStatus, ticket: AuditTicket?) async {
        state.withLock { $0.entries.append(.jobEnded(status, ticket: ticket)) }
    }

    public func recording(_ note: RecordingNote) async {
        let delay = state.withLock { $0.recordingDelay }
        if delay > .zero {
            try? await clock.sleep(for: delay)
        }
        state.withLock { $0.entries.append(.recording(note)) }
    }

    public func note(_ note: AuditNote) {
        state.withLock { $0.entries.append(.note(note)) }
    }
}
