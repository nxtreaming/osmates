import Foundation
import OSMatesDomain

// A filtered run's credential routes (ADR-0160 points 5 and 12): asked of osmatesd on each network the filter takes,
// with the address the guest reaches the Mac at, again after a rejoin, and set live by osmatesd as grants change.
struct RunnerCredentials {
    var routes: CredentialRoutes?
    var gateway: IPAddress?
    var gateways: Task<Void, Never>?
    // What the agent last said of the authority in its trust, in this run.
    var trust: GuestTrustState?
    // The install under way, which a program's start waits for (ADR-0160 point 4).
    var installing: (number: Int, since: SuspendingClock.Instant)?
    var installs = 0
}

extension VirtualMachineRunner {
    func followCredentialGateways() {
        guard let egress, credentialState.gateways == nil else { return }
        let stream = egress.gateways
        credentialState.gateways = Task { [weak self] in
            for await gateway in stream {
                await self?.askCredentialRoutes(gateway: gateway)
            }
        }
    }

    func endCredentialRoutes() {
        credentialState.gateways?.cancel()
        credentialState.gateways = nil
        if credentialState.routes != nil {
            applyCredentialRoutes(nil)
        }
    }

    func askCredentialRoutes(gateway: IPAddress) async {
        credentialState.gateway = gateway
        do {
            applyCredentialRoutes(try await coordinator.credentialRoutes(gateway: gateway, worker: worker, for: id))
        } catch {
            log("osmatesd did not give the machine's credential routes: \(error)")
        }
    }

    // A restarted osmatesd serves the grants on listeners of its own.
    func askCredentialRoutesAgain() async {
        guard let gateway = credentialState.gateway else { return }
        await askCredentialRoutes(gateway: gateway)
    }

    private func applyCredentialRoutes(_ routes: CredentialRoutes?) {
        let before = credentialState.routes
        credentialState.routes = routes
        // Trust stays when routes go; only the person removes it (ADR-0160 point 7).
        if let routes, routes.authority != before?.authority {
            startTrustInstall()
        }
        let coordinator = coordinator
        let id = id
        let worker = worker
        let admit: CredentialAdmission = { @Sendable sourcePort, host in
            try await coordinator.admitCredentialFlow(sourcePort: sourcePort, host: host, worker: worker, for: id)
        }
        egress?.setCredentialRoutes(routes, admit: routes == nil ? nil : admit)
    }

    public func setCredentialRoutes(_ routes: CredentialRoutes?) async throws {
        applyCredentialRoutes(routes)
    }

    // osmatesd's proxy records, which the log, Network Activity and the events take as the filter's.
    public func noteEgress(_ records: [EgressRecord]) async throws {
        await take(records.filter { $0.type == .credential && $0.machine == id })
    }

    // MARK: - The authority in the guest's trust (ADR-0160 point 7)

    // On each agent connection, after an update or a revert too, and whenever routes name an authority anew.
    func startTrustInstall() {
        guard let routes = credentialState.routes, let agent = readyAgent() else { return }
        credentialState.installs += 1
        let number = credentialState.installs
        credentialState.installing = (number, .now)
        Task { [weak self] in
            await self?.installTrust(routes.authority, with: agent, number: number)
        }
    }

    private func installTrust(_ authority: Data, with agent: any GuestAgent, number: Int) async {
        do {
            note(try await agent.setTrust(.install(authority: authority, approve: false)))
        } catch ServiceError.guestFeatureUnavailable(let reason), ServiceError.guestRequestFailed(let reason) {
            note(.unavailable(reason: reason))
        } catch {
            log("The guest agent did not answer trust/set: \(error)")
        }
        if credentialState.installing?.number == number {
            credentialState.installing = nil
        }
    }

    private func note(_ state: GuestTrustState) {
        if state != credentialState.trust {
            log("The guest's trust of the credential authority: \(state)")
        }
        credentialState.trust = state
    }

    // A program's start waits for the install, at most `trustWait` after it began, so it finds the authority trusted.
    func waitForTrust() async {
        while let installing = credentialState.installing, SuspendingClock.now - installing.since < timing.trustWait,
            !Task.isCancelled
        {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    // The person's: an install a macOS guest's administrator approves, or the removal.
    public func setTrust(_ request: GuestTrustRequest) async throws -> GuestTrustState {
        let state: GuestTrustState
        do {
            state = try await withGuestAgent(throughUpdates: true) { try await $0.setTrust(request) }
        } catch ServiceError.guestFeatureUnavailable(let reason) {
            note(.unavailable(reason: reason))
            throw ServiceError.guestFeatureUnavailable(reason)
        }
        note(state)
        return state
    }
}
