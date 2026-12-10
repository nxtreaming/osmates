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
    // The decisions `records` has not sent yet, refusals it holds to the end of their second among them, which then
    // never reach `records` (ADR-0242 point 2).
    func takePending() -> [EgressRecord]
    // The run's end: its flows end, the connections it relays close, and `records` finishes with the last ones.
    func stop()
    // TLS flows whose hello names a route's host and port go to osmatesd's listener on 127.0.0.1, each admitted by
    // `admit` before its first byte, and UDP there is refused; the gateway serves the routes' revocation list on
    // `CredentialRoutes.revocationPort`. Nil: none (ADR-0160).
    func setCredentialRoutes(_ routes: CredentialRoutes?, admit: CredentialAdmission?)
    // The address the guest reaches the Mac at, each time a port on a network with another one takes over.
    var gateways: AsyncStream<IPAddress> { get }
    // The answer to a DNS query a program in the guest sent its agent, over UDP or TCP: by the run's policy, as the
    // filter answers DNS over TCP, through the Mac's resolver, within the size its transport takes (ADR-0015,
    // amended).
    func answerGuestDNS(_ message: [UInt8], overTCP: Bool) async -> [UInt8]
}

// The filter connected from the port to osmatesd's listener with a guest's flow to the host.
public typealias CredentialAdmission = @Sendable (_ sourcePort: UInt16, _ host: CredentialHost) async throws -> Void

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
