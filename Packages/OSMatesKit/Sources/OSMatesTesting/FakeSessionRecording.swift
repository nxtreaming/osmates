import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// Every call a recorder was told of, in order.
public final class FakeSessionRecording: SessionRecording, Sendable {
    public enum Entry: Hashable, Sendable {
        case willServe(RecordedCall)
        case served(UInt64, RecordedReply)
        case leaseStarted(MachineLease, screen: Bool)
        case output(AuditTicket, JobID, GuestOutputStream, Data)
        case jobEnded(AuditTicket, JobStatus)
        case note(VirtualMachineEvent)
        case sessionEnded(AgentSessionID)
        case closeAll(RecordingCloseReason)
    }

    private let state = Mutex<[Entry]>([])
    private let leaseStarts = Mutex<(holds: Bool, waiting: [CheckedContinuation<Void, Never>])>((false, []))

    public init() {}

    public var entries: [Entry] {
        state.withLock { $0 }
    }

    public var calls: [RecordedCall] {
        entries.compactMap { if case .willServe(let call) = $0 { call } else { nil } }
    }

    public var notes: [VirtualMachineEvent] {
        entries.compactMap { if case .note(let event) = $0 { event } else { nil } }
    }

    private func add(_ entry: Entry) {
        state.withLock { $0.append(entry) }
    }

    // Lease starts wait until `releaseLeaseStarts()`, as a recorder whose first screen takes its 2 seconds.
    public func holdLeaseStarts() {
        leaseStarts.withLock { $0.holds = true }
    }

    public func releaseLeaseStarts() {
        let waiting = leaseStarts.withLock { starts in
            starts.holds = false
            defer { starts.waiting = [] }
            return starts.waiting
        }
        for continuation in waiting {
            continuation.resume()
        }
    }

    public var heldLeaseStarts: Int {
        leaseStarts.withLock { $0.waiting.count }
    }

    public func willServe(_ call: RecordedCall) async { add(.willServe(call)) }
    public func served(_ seq: UInt64, _ reply: RecordedReply) async { add(.served(seq, reply)) }
    public func leaseStarted(_ lease: MachineLease, screen: Bool) async {
        add(.leaseStarted(lease, screen: screen))
        await withCheckedContinuation { continuation in
            let waits = leaseStarts.withLock { starts in
                if starts.holds { starts.waiting.append(continuation) }
                return starts.holds
            }
            if !waits { continuation.resume() }
        }
    }

    public func output(_ ticket: AuditTicket, job: JobID, _ stream: GuestOutputStream, _ data: Data) async {
        add(.output(ticket, job, stream, data))
    }

    public func jobEnded(_ ticket: AuditTicket, _ status: JobStatus) async { add(.jobEnded(ticket, status)) }
    public func note(_ event: VirtualMachineEvent) { add(.note(event)) }
    public func sessionEnded(_ session: AgentSessionID) async { add(.sessionEnded(session)) }
    public func closeAll(_ reason: RecordingCloseReason) async { add(.closeAll(reason)) }
}
