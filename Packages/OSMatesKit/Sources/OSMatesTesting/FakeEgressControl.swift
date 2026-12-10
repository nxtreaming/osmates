import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// A filter that records the policies it was given and sends the records a test hands it.
public final class FakeEgressControl: EgressControl {
    private struct State {
        var policies: [EgressPolicy] = []
        var last: [[EgressRecord]] = []
        var stops = 0
        var routes: [CredentialRoutes?] = []
        var admit: CredentialAdmission?
        var dnsQueries: [(message: [UInt8], overTCP: Bool)] = []
        var pending: [EgressRecord] = []
    }

    private let state = Mutex(State())
    public let records: AsyncStream<[EgressRecord]>
    private let continuation: AsyncStream<[EgressRecord]>.Continuation
    public let gateways: AsyncStream<IPAddress>
    private let gatewayContinuation: AsyncStream<IPAddress>.Continuation

    public init() {
        (records, continuation) = AsyncStream.makeStream(of: [EgressRecord].self)
        (gateways, gatewayContinuation) = AsyncStream.makeStream(of: IPAddress.self)
    }

    // The credential routes the runner set, in order (ADR-0160).
    public var credentialRoutes: [CredentialRoutes?] {
        state.withLock { $0.routes }
    }

    public func setCredentialRoutes(_ routes: CredentialRoutes?, admit: CredentialAdmission?) {
        state.withLock {
            $0.routes.append(routes)
            $0.admit = admit
        }
    }

    // As the filter connects a guest's flow to osmatesd's listener.
    public func admit(sourcePort: UInt16, host: CredentialHost) async throws {
        guard let admit = state.withLock({ $0.admit }) else {
            throw ServiceError.invalidInput("The filter has no credential routes.")
        }
        try await admit(sourcePort, host)
    }

    // A port on a network whose gateway is `gateway` took over.
    public func takeNetwork(gateway: IPAddress) {
        gatewayContinuation.yield(gateway)
    }

    public var policies: [EgressPolicy] {
        state.withLock { $0.policies }
    }

    public func apply(_ policy: EgressPolicy) {
        state.withLock { $0.policies.append(policy) }
    }

    public func status() -> EgressFilterStatus {
        EgressFilterStatus()
    }

    public func send(_ records: [EgressRecord]) {
        continuation.yield(records)
    }

    // Records the filter holds until `takePending` takes them, as a refusal held to the end of its second.
    public func hold(_ records: [EgressRecord]) {
        state.withLock { $0.pending += records }
    }

    public func takePending() -> [EgressRecord] {
        state.withLock { state in
            defer { state.pending = [] }
            return state.pending
        }
    }

    // A batch the filter sends as it stops, after those before it and before its records finish.
    public func sendAtStop(_ records: [EgressRecord]) {
        state.withLock { $0.last.append(records) }
    }

    // The guest's queries its agent sent on, in order; each is answered with its own bytes, the QR bit set.
    public var dnsQueries: [(message: [UInt8], overTCP: Bool)] {
        state.withLock { $0.dnsQueries }
    }

    public func answerGuestDNS(_ message: [UInt8], overTCP: Bool) async -> [UInt8] {
        state.withLock { $0.dnsQueries.append((message, overTCP)) }
        var answer = message
        if answer.count > 2 { answer[2] |= 0x80 }
        return answer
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
        gatewayContinuation.finish()
    }
}
