import Foundation
import OSMatesDomain

// osmatesd's TLS listeners on 127.0.0.1, one a running machine with grants, which put each value in its placeholder's
// place on requests to the credential's hosts (ADR-0160). Only `CredentialBroker` calls it; the application never
// sees a key.
public protocol CredentialProxy: Sendable {
    // The authority's certificate and revocation list, made on the first call.
    func authority() async throws -> CredentialAuthority
    // A new listener when the hosts or the gateway changed or the leaf ends within `CredentialPlan.renewal`, the old
    // one draining; otherwise the plan changes in place for the next request.
    func serve(_ plan: CredentialPlan) async throws -> CredentialListener
    // The machine's listeners close, their connections with them.
    func stop(machine: VirtualMachineID) async
    // The next connection to the machine's listener from `sourcePort` on 127.0.0.1 is the guest's flow to `host`, for
    // `CredentialPlan.admissionWait`.
    func admit(sourcePort: UInt16, host: CredentialHost, machine: VirtualMachineID) async throws
    // Requests with a substitution, a misplaced placeholder or a refusal, without a value.
    var exchanges: AsyncStream<CredentialExchange> { get }
}

public struct CredentialAuthority: Hashable, Sendable {
    public var certificate: Data
    public var revocationList: Data

    public init(certificate: Data, revocationList: Data) {
        self.certificate = certificate
        self.revocationList = revocationList
    }
}

// What a machine's listener serves: its grants with the values of the active ones, the gateway its leaf names for the
// revocation list, and the policy whose address rules the connections to the hosts follow.
public struct CredentialPlan: Hashable, Sendable {
    public static let renewal = Duration.seconds(7 * 24 * 60 * 60)
    public static let leafLifetime = Duration.seconds(30 * 24 * 60 * 60)
    public static let admissionWait = Duration.seconds(2)
    public static let drain = Duration.seconds(120)

    public var machine: VirtualMachineID
    public var gateway: IPAddress
    public var entries: [CredentialPlanEntry]
    public var policy: EgressPolicy

    public init(machine: VirtualMachineID, gateway: IPAddress, entries: [CredentialPlanEntry], policy: EgressPolicy) {
        self.machine = machine
        self.gateway = gateway
        self.entries = entries
        self.policy = policy
    }

    // Every host of every grant, active or ended, so that an ended one is told why.
    public var hosts: [CredentialHost] {
        Array(Set(entries.flatMap(\.hosts))).sorted()
    }
}

public struct CredentialListener: Hashable, Sendable {
    public var port: UInt16
    public var hosts: [CredentialHost]
    public var leafEnds: Date

    public init(port: UInt16, hosts: [CredentialHost], leafEnds: Date) {
        self.port = port
        self.hosts = hosts
        self.leafEnds = leafEnds
    }
}

// One request through a listener, as the egress log records it (ADR-0160 point 10).
public struct CredentialExchange: Hashable, Sendable {
    public enum Outcome: Hashable, Sendable {
        // Sent on; the status is the service's.
        case forwarded
        // Answered by the proxy itself.
        case refused(CredentialSubstitution.Reason)
        // The service could not be reached, its certificate failed, its address is refused or it answered in a way
        // the proxy can't scan.
        case failed(String)
    }

    public var machine: VirtualMachineID
    public var host: CredentialHost
    public var method: String
    // Without its query.
    public var path: String
    public var status: Int
    public var used: [CredentialID]
    public var misplaced: [CredentialSubstitution.Misplacement]
    public var bytesOut: UInt64
    public var bytesIn: UInt64
    public var redactions: Int
    public var outcome: Outcome
    public var at: Date

    public init(
        machine: VirtualMachineID, host: CredentialHost, method: String, path: String, status: Int,
        used: [CredentialID] = [], misplaced: [CredentialSubstitution.Misplacement] = [], bytesOut: UInt64 = 0,
        bytesIn: UInt64 = 0, redactions: Int = 0, outcome: Outcome, at: Date = .now
    ) {
        self.machine = machine
        self.host = host
        self.method = method
        self.path = String(path.prefix { $0 != "?" })
        self.status = status
        self.used = used
        self.misplaced = misplaced
        self.bytesOut = bytesOut
        self.bytesIn = bytesIn
        self.redactions = redactions
        self.outcome = outcome
        self.at = at
    }

    // Only these reach the log: a request that used, carried or was refused a credential.
    public var isRecorded: Bool {
        if case .forwarded = outcome { return !used.isEmpty || !misplaced.isEmpty || redactions > 0 }
        return true
    }

    // By credential names, which the caller knows.
    public func record(names: [CredentialID: String]) -> EgressRecord {
        let decision: EgressRecord.Decision
        let reason: EgressReason
        switch outcome {
        case .forwarded:
            (decision, reason) = (.allowed, .credential)
        case .refused(.grantEnded):
            (decision, reason) = (.refused, .grantEnded)
        case .refused:
            (decision, reason) = (.refused, .refusedRequest)
        case .failed:
            (decision, reason) = (.refused, .upstream)
        }
        let credentials = Set(used + misplaced.map(\.credential)).map { names[$0] ?? $0.description }.sorted()
        return .credential(
            host: host, method: method, target: path, status: status, credentials: credentials, decision: decision,
            reason: reason, bytesOut: bytesOut, bytesIn: bytesIn, redactions: redactions,
            misplaced: Array(Set(misplaced.map(\.location.description))).sorted(), machine: machine, at: at)
    }
}
