import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// A proxy with listeners on made-up ports: a new port when the hosts or the gateway change or the leaf ends within the
// renewal, the plan kept in place otherwise, as `NetworkCredentialProxy` does (ADR-0160).
public final class FakeCredentialProxy: CredentialProxy {
    public struct Admission: Hashable, Sendable {
        public var sourcePort: UInt16
        public var host: CredentialHost
        public var machine: VirtualMachineID
    }

    private struct Listening {
        var listener: CredentialListener
        var gateway: IPAddress
    }

    private struct State {
        var plans: [CredentialPlan] = []
        var listening: [VirtualMachineID: Listening] = [:]
        var stops: [VirtualMachineID] = []
        var admissions: [Admission] = []
        var nextPort: UInt16 = 40_000
        var failure: ServiceError?
    }

    public static let authority = CredentialAuthority(
        certificate: Data("authority".utf8), revocationList: Data("revocation list".utf8))

    private let state = Mutex(State())
    private let now: @Sendable () -> Date
    public let exchanges: AsyncStream<CredentialExchange>
    private let continuation: AsyncStream<CredentialExchange>.Continuation

    public init(now: @escaping @Sendable () -> Date = { .now }) {
        self.now = now
        (exchanges, continuation) = AsyncStream.makeStream(of: CredentialExchange.self)
    }

    public func authority() async throws -> CredentialAuthority {
        Self.authority
    }

    public func serve(_ plan: CredentialPlan) async throws -> CredentialListener {
        let date = now()
        return try state.withLock { state in
            if let failure = state.failure { throw failure }
            state.plans.append(plan)
            if let kept = state.listening[plan.machine], kept.listener.hosts == plan.hosts,
                kept.gateway == plan.gateway,
                kept.listener.leafEnds > date.addingTimeInterval(CredentialPlan.renewal.timeInterval)
            {
                return kept.listener
            }
            state.nextPort += 1
            let listener = CredentialListener(
                port: state.nextPort, hosts: plan.hosts,
                leafEnds: date.addingTimeInterval(CredentialPlan.leafLifetime.timeInterval))
            state.listening[plan.machine] = Listening(listener: listener, gateway: plan.gateway)
            return listener
        }
    }

    public func stop(machine: VirtualMachineID) async {
        state.withLock { state in
            state.listening[machine] = nil
            state.stops.append(machine)
        }
    }

    public func admit(sourcePort: UInt16, host: CredentialHost, machine: VirtualMachineID) async throws {
        try state.withLock { state in
            guard state.listening[machine]?.listener.hosts.contains(host) == true else {
                throw ServiceError.invalidInput("\(host) is not served for the machine.")
            }
            state.admissions.append(Admission(sourcePort: sourcePort, host: host, machine: machine))
        }
    }

    // Every plan served, oldest first.
    public var plans: [CredentialPlan] {
        state.withLock { $0.plans }
    }

    public var stops: [VirtualMachineID] {
        state.withLock { $0.stops }
    }

    public var admissions: [Admission] {
        state.withLock { $0.admissions }
    }

    public func listener(of machine: VirtualMachineID) -> CredentialListener? {
        state.withLock { $0.listening[machine]?.listener }
    }

    // The next serves fail with `failure` until it is set to nil.
    public func failServes(with failure: ServiceError?) {
        state.withLock { $0.failure = failure }
    }

    public func send(_ exchange: CredentialExchange) {
        continuation.yield(exchange)
    }
}
