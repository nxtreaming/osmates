import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// osmatesd's side of Cloud Clients as the helper sees it: what it was told, and the answers a test scripts (ADR-0194).
public final class FakeCloudClients: CloudClientHelperService, Sendable {
    public struct Calls: Sendable {
        public var reports: [CloudState] = []
        public var records: [FunnelRecord?] = []
        public var registrations: [CloudRegistration] = []
        public var consents: [CloudConsentRequest] = []
        public var tokens: [CloudTokenRequest] = []
        public var checks: [RemoteTokenDigest] = []
    }

    private let state = Mutex(
        (
            calls: Calls(), clients: [String: CloudClientRecord](), consent: Result<String, ServiceError>.success(""),
            token: CloudTokenOutcome.refused(OAuthError(.invalidGrant, "scripted")),
            access: [RemoteTokenDigest: CloudAccess]()
        ))

    public init() {}

    public var calls: Calls { state.withLock { $0.calls } }

    public func know(_ client: CloudClientRecord) {
        state.withLock { $0.clients[client.id] = client }
    }

    // What the Mac answers the next request: a code, or why not.
    public func answerConsents(with outcome: Result<String, ServiceError>) {
        state.withLock { $0.consent = outcome }
    }

    public func answerTokens(with outcome: CloudTokenOutcome) {
        state.withLock { $0.token = outcome }
    }

    public func take(_ token: RemoteTokenSecret, for access: CloudAccess) {
        state.withLock { $0.access[token.digest] = access }
    }

    public func reportCloud(_ state: CloudState) async throws {
        self.state.withLock { $0.calls.reports.append(state) }
    }

    public func recordFunnel(_ record: FunnelRecord?) async throws {
        state.withLock { $0.calls.records.append(record) }
    }

    public func registerCloudClient(_ registration: CloudRegistration) async throws -> CloudRegistered {
        let secret = registration.authMethod == .none ? nil : CloudSecret.make(CloudSecret.clientSecret)
        let client = CloudClientRecord(
            name: registration.name, redirectURIs: registration.redirectURIs, authMethod: registration.authMethod,
            secret: secret?.digest, registeredAt: .now)
        state.withLock {
            $0.calls.registrations.append(registration)
            $0.clients[client.id] = client
        }
        return CloudRegistered(client: client, secret: secret?.text)
    }

    public func cloudClient(_ id: String) async throws -> CloudClientRecord? {
        state.withLock { $0.clients[id] }
    }

    public func requestCloudConsent(_ request: CloudConsentRequest) async throws -> String {
        let outcome = state.withLock { state in
            state.calls.consents.append(request)
            return state.consent
        }
        return try outcome.get()
    }

    public func cloudToken(_ request: CloudTokenRequest) async throws -> CloudTokenOutcome {
        state.withLock { state in
            state.calls.tokens.append(request)
            return state.token
        }
    }

    public func checkCloudToken(_ token: RemoteTokenDigest) async throws -> CloudAccess {
        let found = state.withLock { state in
            state.calls.checks.append(token)
            return state.access.first { $0.key.matches(token) }?.value
        }
        guard let found else { throw ServiceError.remoteTokenRefused }
        return found
    }
}

// Tailscale's serve config for one port, as `tailscale funnel` would leave it (ADR-0194).
public final class FakeFunnel: FunnelControl, Sendable {
    public enum Step: Hashable, Sendable {
        case add(FunnelRecord)
        case remove(FunnelRecord)
    }

    private let state = Mutex(
        (
            port: FunnelPort?.none, steps: [Step](), failure: CloudProblem?.none, allowed: true, held: false,
            adding: [CheckedContinuation<Void, Never>]()
        ))

    public init(port: FunnelPort? = nil, allowed: Bool = true) {
        state.withLock {
            $0.port = port
            $0.allowed = allowed
        }
    }

    public var port: FunnelPort? { state.withLock { $0.port } }
    public var steps: [Step] { state.withLock { $0.steps } }
    // Adds that wait for `release()`.
    public var adding: Int { state.withLock { $0.adding.count } }

    // A slow `tailscale funnel`: adds wait until `release()`, whatever cancels their task.
    public func hold() {
        state.withLock { $0.held = true }
    }

    public func release() {
        let waiting = state.withLock { state in
            state.held = false
            defer { state.adding = [] }
            return state.adding
        }
        for add in waiting {
            add.resume()
        }
    }

    // The person's own change of the port.
    public func set(_ port: FunnelPort?) {
        state.withLock { $0.port = port }
    }

    public func fail(_ problem: CloudProblem?) {
        state.withLock { $0.failure = problem }
    }

    // The tailnet's policy giving the node Funnel, or taking it away.
    public func allow(_ allowed: Bool) {
        state.withLock { $0.allowed = allowed }
    }

    public func allowsFunnel() async throws(CloudProblem) -> Bool {
        let (allowed, failure) = state.withLock { ($0.allowed, $0.failure) }
        if let failure { throw failure }
        return allowed
    }

    public func port(_ port: UInt16, of name: TailnetName) async throws(CloudProblem) -> FunnelPort? {
        let (found, failure) = state.withLock { ($0.port, $0.failure) }
        if let failure { throw failure }
        return found
    }

    public func add(_ record: FunnelRecord) async throws(CloudProblem) {
        if let failure = state.withLock({ $0.failure }) { throw failure }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let waits = state.withLock { state in
                if state.held { state.adding.append(continuation) }
                return state.held
            }
            if !waits { continuation.resume() }
        }
        state.withLock {
            $0.steps.append(.add(record))
            $0.port = FunnelPort(forward: record.forward, funnel: true)
        }
    }

    public func remove(_ record: FunnelRecord) async throws(CloudProblem) {
        if let failure = state.withLock({ $0.failure }) { throw failure }
        state.withLock {
            $0.steps.append(.remove(record))
            $0.port = nil
        }
    }
}

// Client ID metadata documents by their URL.
public final class FakeClientDocuments: ClientDocumentSource, Sendable {
    private let state = Mutex((documents: [String: Data](), fetches: 0))

    public init(_ documents: [String: Data] = [:]) {
        state.withLock { $0.documents = documents }
    }

    public var fetches: Int { state.withLock { $0.fetches } }

    public func document(_ url: String) async throws -> Data {
        let found = state.withLock { state in
            state.fetches += 1
            return state.documents[url]
        }
        guard let found else { throw URLError(.fileDoesNotExist) }
        return found
    }
}

// The person's side of Cloud Clients: the allowed clients and the answers the Mac is asked for (ADR-0194).
public final class FakeCloudClientService: CloudClientService, Sendable {
    private let state = Mutex(
        (
            grants: [CloudGrant](), consents: CloudConsents(), answers: [(CloudConsentID, Bool)](),
            revoked: [CloudGrantID]()
        ))

    public init(grants: [CloudGrant] = []) {
        state.withLock { $0.grants = grants }
    }

    public var answers: [(CloudConsentID, Bool)] { state.withLock { $0.answers } }
    public var revoked: [CloudGrantID] { state.withLock { $0.revoked } }

    // A new page of what waits, as osmatesd's next answer would bring it.
    public func wait(_ pending: [CloudConsent]) {
        state.withLock { $0.consents = CloudConsents(sequence: $0.consents.sequence + 1, pending: pending) }
    }

    public func cloudGrants() async throws -> [CloudGrant] {
        state.withLock { $0.grants }
    }

    public func revokeCloudGrant(_ id: CloudGrantID) async throws {
        state.withLock { state in
            state.revoked.append(id)
            state.grants.removeAll { $0.id == id }
        }
    }

    public func cloudConsents(after sequence: UInt64?, waiting wait: Duration) async throws -> CloudConsents {
        let deadline = ContinuousClock.now + wait
        while let sequence, state.withLock({ $0.consents.sequence }) == sequence, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        return state.withLock { $0.consents }
    }

    public func answerCloudConsent(_ id: CloudConsentID, allow: Bool) async throws {
        state.withLock { state in
            guard state.consents.pending.contains(where: { $0.id == id }) else { return }
            state.answers.append((id, allow))
            state.consents = CloudConsents(
                sequence: state.consents.sequence + 1, pending: state.consents.pending.filter { $0.id != id })
        }
    }
}
