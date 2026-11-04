import Foundation
import OSMatesDomain

// The worker's filter, which every frame of a filtered run crosses: every engine run, and a Virtualization.framework
// run that began with a policy that limits it. It starts with nothing allowed (ADR-0086).
public protocol EgressControl: Sendable {
    // From now on, for new flows and the ones it has: a flow the policy now refuses is reset.
    func apply(_ policy: EgressPolicy)
    func status() -> EgressFilterStatus
    // Its decisions, in batches, as they come; a filter has one stream for its life.
    var records: AsyncStream<[EgressRecord]> { get }
    // The run's end: its flows end, the connections it relays close, and `records` finishes with the last ones.
    func stop()
}

// What the filter counted since the run began, and what it saw of the network, which readiness reports for a run that
// sends no network/check (ADR-0086 decision 14).
public struct EgressFilterStatus: Hashable, Sendable {
    public var allowed: Int
    public var refused: Int
    // The forwarder's upstream did not answer its last queries.
    public var upstreamSilent: Bool
    // Allowed flows off the network got no answer for 30 seconds.
    public var isolated: Bool

    public init(allowed: Int = 0, refused: Int = 0, upstreamSilent: Bool = false, isolated: Bool = false) {
        self.allowed = allowed
        self.refused = refused
        self.upstreamSilent = upstreamSilent
        self.isolated = isolated
    }
}
