import Foundation
import OSMatesDomain

// The person's credentials and the machines they are granted to. A grant, its renewal, revoke and end go through the
// settings path of ADR-0045 in the machine's turn, and each is a `credential` event of the machine (ADR-0160).
extension VirtualMachineSupervisor: CredentialService {
    public func credentials() async throws -> [CredentialSummary] {
        let definitions = try await credentialLibrary().definitions()
        let machines = try await library.machines()
        let date = Date.now
        return definitions.map { Self.summary(of: $0, among: machines, at: date) }
    }

    // Adding, changing and granting a credential need the edition; one set keeps serving, and revoking or removing it
    // never needs it (ADR-0164 point 9).
    public func addCredential(_ request: CredentialRequest, value: Data) async throws -> CredentialSummary {
        try await editions.require(.proxyCredentials, .add)
        return CredentialSummary(try await credentialLibrary().add(request, value: value))
    }

    public func changeCredential(named name: String, _ change: CredentialChange, value: Data?) async throws
        -> CredentialSummary
    {
        try await editions.require(.proxyCredentials, .add)
        let credentials = try credentialLibrary()
        // Each machine it is granted to must allow its new hosts as a new grant would.
        if let uses = change.uses {
            let definition = try await credentials.definition(named: name)
            for machine in try await library.machines() where machine.holds(definition.id) {
                try Self.check(uses, on: machine)
            }
        }
        let (_, after) = try await credentials.change(named: name, change, value: value)
        let machines = try await library.machines()
        // A running machine's proxy keeps the value and hosts it was served with until it is served again.
        if change.value || change.uses != nil {
            for machine in machines where machine.holds(after.id) {
                await replanCredentialsInTurn(of: machine.id)
            }
        }
        return Self.summary(of: after, among: machines, at: .now)
    }

    public func removeCredential(named name: String) async throws -> CredentialSummary {
        let credentials = try credentialLibrary()
        let definition = try await credentials.definition(named: name)
        let machines = try await library.machines()
        let removed = Self.summary(of: definition, among: machines, at: .now)
        for machine in machines where machine.holds(definition.id) {
            _ = try await changeInTurn(.revokeCredential(definition.id), of: machine.id.description)
        }
        try await credentials.remove(definition.id)
        return removed
    }

    public func grantCredential(_ request: CredentialGrantRequest) async throws -> CredentialSummary {
        let definition = try await credentialLibrary().definition(named: request.credential)
        let now = Date.now
        let expiry: CredentialExpiry
        do {
            expiry = try request.lifetime.expiry(from: now)
        } catch {
            throw ServiceError.invalidCredential(error.description)
        }
        let grant = CredentialGrant(
            credential: definition.id, grantedAt: now, expiry: expiry, includesClones: request.includesClones)
        _ = try await changeInTurn(.grantCredential(grant), of: request.machine)
        return Self.summary(of: definition, among: try await library.machines(), at: .now)
    }

    public func revokeCredential(named name: String, from machines: CredentialRevocation) async throws
        -> CredentialSummary
    {
        let definition = try await credentialLibrary().definition(named: name)
        let all = try await library.machines()
        switch machines {
        case .machine(let named):
            guard let machine = all.first(where: { $0.isNamed(named) }) else { throw ServiceError.noSuchMachine(named) }
            guard machine.holds(definition.id) else {
                throw ServiceError.credentialNotGranted(credential: name, machine: machine.name)
            }
            _ = try await changeInTurn(.revokeCredential(definition.id), of: machine.id.description)
        case .all:
            for machine in all where machine.holds(definition.id) {
                _ = try await changeInTurn(.revokeCredential(definition.id), of: machine.id.description)
            }
        }
        return Self.summary(of: definition, among: try await library.machines(), at: .now)
    }

    // The person's: an install a macOS guest's administrator approves, or the removal, refused while the machine has
    // grants (ADR-0160 point 7).
    public func trustCredentialAuthority(on name: String, remove: Bool) async throws -> GuestTrustState {
        guard let broker else { throw ServiceError.invalidInput("This osmatesd keeps no credentials.") }
        let machine = try await library.machine(named: name)
        let request: GuestTrustRequest
        if remove {
            guard machine.grants.isEmpty else { throw ServiceError.credentialsStillGranted(machine: machine.name) }
            request = .remove
        } else {
            try await editions.require(.proxyCredentials, .add)
            request = .install(authority: try await broker.authority().certificate, approve: true)
        }
        let control = try await startedMachine(machine.id)
        do {
            return try await answered(by: machine.id, call: "the guest's trust", within: Self.trustAnswer) {
                try await control.setTrust(request)
            }
        } catch ServiceError.guestFeatureUnavailable(let reason) {
            throw ServiceError.credentialTrustUnavailable(machine: machine.name, reason: reason)
        }
    }

    // The agent waits 60 seconds for the administrator, and a Linux trust tool takes some.
    static let trustAnswer = Duration.seconds(120)

    // A start sent again carries what the first did (ADR-0160 point 4).
    func withCredentials(_ request: GuestRequest, in id: VirtualMachineID) async -> GuestRequest {
        guard case .startProcess(var process, let processID, let again) = request, credentials != nil else {
            return request
        }
        let key = GuestProcessID(machine: id, process: processID)
        if let sent = credentialEnvironments[key] {
            process.environment = sent
            return .startProcess(process, id: processID, again: again)
        }
        guard let credentials, let machine = await library.machine(id: id), !machine.grants.isEmpty else {
            return request
        }
        var variables: [CredentialID: String] = [:]
        for grant in machine.grants {
            variables[grant.credential] = try? await credentials.definition(grant.credential)?.variable
        }
        let environment = CredentialEnvironment.adding(
            machine.grants, variables: variables, for: machine.operatingSystem, to: process.environment, at: .now)
        guard environment != process.environment else { return request }
        process.environment = environment
        credentialEnvironments[key] = environment
        return .startProcess(process, id: processID, again: again)
    }

    // The credentials granted to a library machine, each with its grant there alone, for `vm info` and vm_info.
    func grantedCredentials(of machine: MachineConfiguration) async -> [CredentialSummary]? {
        guard let credentials, !machine.grants.isEmpty else { return nil }
        let date = Date.now
        var summaries: [CredentialSummary] = []
        for grant in machine.grants {
            guard let definition = try? await credentials.definition(grant.credential) else { continue }
            summaries.append(
                CredentialSummary(
                    definition,
                    grants: [
                        CredentialGrantSummary(machine: machine.name, machineID: machine.id, grant: grant, at: date)
                    ]))
        }
        return summaries.sorted { $0.name < $1.name }
    }

    // Each grant's credential by name, or by its identifier once the credential is gone.
    func grantedNames(of machine: MachineConfiguration) async -> [String] {
        var names: [String] = []
        for grant in machine.grants {
            let definition = try? await credentials?.definition(grant.credential)
            names.append(definition?.name ?? grant.credential.description)
        }
        return names.sorted()
    }

    // In the machine's turn, so that a policy changed meanwhile counts, as does a credential removed meanwhile.
    func checkGrant(_ grant: CredentialGrant, on machine: MachineConfiguration) async throws {
        guard let definition = try await credentialLibrary().definition(grant.credential) else {
            throw ServiceError.noSuchCredential(grant.credential.description)
        }
        try Self.check(definition.uses, on: machine)
    }

    static func check(_ uses: [CredentialUse], on machine: MachineConfiguration) throws {
        switch machine.egressPolicy.grantProblem(for: uses, engine: machine.engine) {
        case .unfiltered?:
            throw ServiceError.credentialNeedsAllowlist(machine: machine.name)
        case .hostNotAllowed(let host)?:
            throw ServiceError.credentialHostNotAllowed(host: host.description, machine: machine.name)
        case nil:
            break
        }
    }

    // What a recorded change did, by the credential's name; nil when it changed nothing, as a revoke of no grant.
    func credentialEvent(of change: MachineSettingChange, before machine: MachineConfiguration) async
        -> CredentialEvent?
    {
        guard let credential = change.credential else { return nil }
        let existing = machine.grants.first { $0.credential == credential }
        let event: CredentialEvent.Change
        var reason: CredentialGrantEnd.Reason?
        switch change {
        case .grantCredential:
            event = existing == nil ? .granted : .renewed
        case .revokeCredential:
            guard existing != nil else { return nil }
            event = .revoked
        case .endCredential(_, let end):
            guard let existing, existing.ended == nil else { return nil }
            event = .ended
            reason = end.reason
        default:
            return nil
        }
        let definition = try? await credentials?.definition(credential)
        return CredentialEvent(
            credential: definition?.name ?? credential.description, change: event, reason: reason)
    }

    // A grant that lasts until the machine stops ends with its run; a suspension keeps it.
    func endGrantsAtStop(of id: VirtualMachineID) async {
        credentialEnvironments = credentialEnvironments.filter { $0.key.machine != id }
        guard let machine = try? await library.machines().first(where: { $0.id == id }) else { return }
        let end = CredentialGrantEnd(at: .now, reason: .machineStopped)
        for grant in machine.grants where grant.expiry == .machineStop && grant.ended == nil {
            _ = try? await changeInTurn(.endCredential(grant.credential, end), of: id.description)
        }
    }

    private func credentialLibrary() throws -> CredentialLibrary {
        guard let credentials else { throw ServiceError.invalidInput("This osmatesd keeps no credentials.") }
        return credentials
    }

    private static func summary(
        of definition: CredentialDefinition, among machines: [MachineConfiguration], at date: Date
    ) -> CredentialSummary {
        let grants = machines.flatMap { machine in
            machine.grants.filter { $0.credential == definition.id }.map { grant in
                CredentialGrantSummary(machine: machine.name, machineID: machine.id, grant: grant, at: date)
            }
        }
        return CredentialSummary(definition, grants: grants.sorted { $0.machine < $1.machine })
    }
}

extension MachineConfiguration {
    fileprivate func holds(_ credential: CredentialID) -> Bool {
        grants.contains { $0.credential == credential }
    }

    fileprivate func isNamed(_ text: String) -> Bool {
        MachineReference(text).names(self)
    }
}
