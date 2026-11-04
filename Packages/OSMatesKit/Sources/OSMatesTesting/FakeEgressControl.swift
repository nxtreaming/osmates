import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// A filter that records the policies it was given and sends the records a test hands it.
public final class FakeEgressControl: EgressControl {
    private struct State {
        var policies: [EgressPolicy] = []
        var status = EgressFilterStatus()
        var last: [[EgressRecord]] = []
        var stops = 0
    }

    private let state = Mutex(State())
    public let records: AsyncStream<[EgressRecord]>
    private let continuation: AsyncStream<[EgressRecord]>.Continuation

    public init() {
        (records, continuation) = AsyncStream.makeStream(of: [EgressRecord].self)
    }

    public var policies: [EgressPolicy] {
        state.withLock { $0.policies }
    }

    public func apply(_ policy: EgressPolicy) {
        state.withLock { $0.policies.append(policy) }
    }

    public func status() -> EgressFilterStatus {
        state.withLock { $0.status }
    }

    public func setStatus(_ status: EgressFilterStatus) {
        state.withLock { $0.status = status }
    }

    public func send(_ records: [EgressRecord]) {
        continuation.yield(records)
    }

    // A batch the filter sends as it stops, after those before it and before its records finish.
    public func sendAtStop(_ records: [EgressRecord]) {
        state.withLock { $0.last.append(records) }
    }

    public var stopCount: Int {
        state.withLock { $0.stops }
    }

    public func stop() {
        let last = state.withLock { state -> [[EgressRecord]]? in
            state.stops += 1
            return state.stops == 1 ? state.last : nil
        }
        guard let last else { return }
        for batch in last { continuation.yield(batch) }
        continuation.finish()
    }
}
