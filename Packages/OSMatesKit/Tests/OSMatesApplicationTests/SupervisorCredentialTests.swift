import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// Grants go through the settings path in the machine's turn, only onto a filtered run's policy, and are `credential`
// events; clones keep the grants made for them (ADR-0160, ADR-0086 decision 1).
@Suite(.timeLimit(.minutes(1))) struct SupervisorCredentialTests {
    let networks = FakeNetworkProvider()
    let launcher = FakeWorkerLauncher()
    let control = FakeMachineControl()
    let store = FakeMachineStore()
    let keychain = FakeCredentialStore()
    let library: MachineLibrary
    let credentials: CredentialLibrary
    static let value = Data("ghp_4f2a9c0e1b7d".utf8)
    static let api = CredentialUse(
        host: CredentialHost(name: "api.github.com"), place: .header(field: "Authorization", prefix: "Bearer "))
    static let web = CredentialUse(host: CredentialHost(name: "github.com"), place: .basic)
    static let allowlist = EgressPolicy(mode: .allowlist, rules: [try! EgressRule("preset:github")])

    init() {
        library = .fake(store: store)
        credentials = CredentialLibrary(store: keychain)
    }

    func makeSupervisor(editions: Editions = .everything) -> VirtualMachineSupervisor {
        VirtualMachineSupervisor(
            networks: networks, launcher: launcher, library: library, hostNetwork: FakeHostNetwork(),
            processes: FakeProcessMonitor(running: [4242]), processIdentifier: 100, version: "1.0",
            timing: VirtualMachineSupervisor.Timing(rejoinGrace: .milliseconds(50), stopTimeout: .milliseconds(300)),
            credentials: credentials, editions: editions)
    }

    @discardableResult
    func machine(_ supervisor: VirtualMachineSupervisor, _ name: String = "dev", egress: EgressPolicy? = allowlist)
        async throws -> MachineConfiguration
    {
        var request = MachineRequest(
            name: name, image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30)
        request.egress = egress
        return try await supervisor.createMachine(request)
    }

    func windows(egress: EgressPolicy? = nil) async throws {
        try await store.update(
            MachineConfiguration(
                name: "win", operatingSystem: .windows, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
                network: .nat(macAddress: .randomLocallyAdministered()), display: DisplaySpec(width: 1600, height: 900),
                account: GuestAccount(user: "me"), egress: egress))
    }

    func add(_ supervisor: VirtualMachineSupervisor, _ name: String = "gh", uses: [CredentialUse] = [api, web])
        async throws -> CredentialSummary
    {
        try await supervisor.addCredential(CredentialRequest(name: name, uses: uses, variable: nil), value: Self.value)
    }

    func events(_ supervisor: VirtualMachineSupervisor, of machine: String) async throws -> [CredentialEvent] {
        try await supervisor.events(after: nil, of: machine, waiting: .zero).compactMap { event in
            if case .credential(let credential) = event.kind { credential } else { nil }
        }
    }

    // ADR-0164: adding, changing and granting a credential need the edition; what is set stays, and comes off without
    // it.
    @Test func credentialsNeedTheEditionAndComeOffWithoutIt() async throws {
        let edition = FakeEditionSource(.pro())
        let supervisor = makeSupervisor(editions: .over(edition))
        try await machine(supervisor)
        _ = try await add(supervisor)
        _ = try await supervisor.grantCredential(CredentialGrantRequest(credential: "gh", machine: "dev"))
        let lapsed = Entitlement.free(.account, lapse: .ended(on: Date(timeIntervalSince1970: 1_796_083_200)))
        edition.set(lapsed)
        let refusal = ServiceError.editionRequired(.proxyCredentials, lapsed)

        await #expect(throws: refusal) { try await add(supervisor, "npm") }
        await #expect(throws: refusal) {
            try await supervisor.grantCredential(CredentialGrantRequest(credential: "gh", machine: "dev"))
        }
        await #expect(throws: refusal) {
            try await supervisor.changeCredential(named: "gh", CredentialChange(value: true), value: Self.value)
        }
        #expect(try await library.machine(named: "dev").credentials?.count == 1, "the grant set stays")

        _ = try await supervisor.revokeCredential(named: "gh", from: .machine("dev"))
        _ = try await supervisor.removeCredential(named: "gh")
        #expect(try await supervisor.credentials().isEmpty)
    }

    @Test func grantsOntoAnAllowlistThatAllowsEveryHost() async throws {
        let supervisor = makeSupervisor()
        try await machine(supervisor)
        let added = try await add(supervisor)
        let summary = try await supervisor.grantCredential(CredentialGrantRequest(credential: "gh", machine: "dev"))
        let grant = try #require(try await library.machine(named: "dev").credentials?.first)
        #expect(grant.credential == added.id && CredentialPlaceholder.isValid(grant.placeholder))
        #expect(!grant.includesClones && grant.ended == nil)
        guard case .at(let end) = grant.expiry else { throw ExpiryError() }
        #expect(end.timeIntervalSince(grant.grantedAt) == 86_400)
        #expect(summary.grants.map(\.machine) == ["dev"] && summary.grants.first?.placeholder == grant.placeholder)
        #expect(summary.grants.first?.active == true)
        #expect(try await events(supervisor, of: "dev") == [CredentialEvent(credential: "gh", change: .granted)])
        #expect(keychain.valueReads.isEmpty, "a grant reads no value")
    }

    struct ExpiryError: Error {}

    // A grant works only on a filtered run (ADR-0160 point 4, ADR-0086 decision 1).
    @Test func refusesAnOpenMachineOnVirtualizationFramework() async throws {
        let supervisor = makeSupervisor()
        try await machine(supervisor, egress: nil)
        _ = try await add(supervisor)
        await #expect(throws: ServiceError.credentialNeedsAllowlist(machine: "dev")) {
            try await supervisor.grantCredential(CredentialGrantRequest(credential: "gh", machine: "dev"))
        }
        #expect(try await library.machine(named: "dev").credentials == nil)
    }

    // Open would make its next start direct, so a machine on Virtualization.framework keeps a limit while it has
    // grants, ended ones too, until they are revoked (ADR-0160 point 4).
    @Test func refusesOpenOnVirtualizationFrameworkWhileTheMachineHasGrants() async throws {
        let supervisor = makeSupervisor()
        try await machine(supervisor)
        _ = try await add(supervisor)
        let npm = try await add(
            supervisor, "npm", uses: [CredentialUse(host: CredentialHost(name: "github.com"), place: .basic)])
        for name in ["npm", "gh"] {
            _ = try await supervisor.grantCredential(CredentialGrantRequest(credential: name, machine: "dev"))
        }
        var dev = try await library.machine(named: "dev")
        let ended = try #require(dev.credentials?.firstIndex { $0.credential == npm.id })
        dev.credentials?[ended].ended = CredentialGrantEnd(at: .now, reason: .expired)
        try await store.update(dev)
        let refusal = ServiceError.openAccessWithCredentials(machine: "dev", credentials: ["gh", "npm"])
        for edit: EgressEdit in [.mode(.open), .replace(.open)] {
            await #expect(throws: refusal) { try await supervisor.change(.egress(edit), of: "dev") }
        }
        #expect(try await library.machine(named: "dev").egressPolicy == Self.allowlist)
        _ = try await supervisor.change(.egress(.mode(.blocked)), of: "dev")
        _ = try await supervisor.revokeCredential(named: "gh", from: .all)
        await #expect(throws: ServiceError.openAccessWithCredentials(machine: "dev", credentials: ["npm"])) {
            try await supervisor.change(.egress(.mode(.open)), of: "dev")
        }
        _ = try await supervisor.revokeCredential(named: "npm", from: .all)
        _ = try await supervisor.change(.egress(.mode(.open)), of: "dev")
        #expect(try await library.machine(named: "dev").egressPolicy.mode == .open)
    }

    // Only a change to Open is refused: a machine that was Open with grants before still takes a rule for later.
    @Test func aMachineAlreadyOpenWithGrantsKeepsTakingChanges() async throws {
        let supervisor = makeSupervisor()
        try await machine(supervisor)
        _ = try await add(supervisor)
        _ = try await supervisor.grantCredential(CredentialGrantRequest(credential: "gh", machine: "dev"))
        var dev = try await library.machine(named: "dev")
        dev.egress = nil
        try await store.update(dev)
        let rule = try EgressRule("api.github.com")
        _ = try await supervisor.change(.egress(.allow([rule])), of: "dev")
        #expect(try await library.machine(named: "dev").egressPolicy == EgressPolicy(mode: .open, rules: [rule]))
    }

    // Every engine run is filtered, so an engine machine with grants goes Open.
    @Test func anEngineMachineWithGrantsGoesOpen() async throws {
        let supervisor = makeSupervisor()
        try await windows(egress: Self.allowlist)
        _ = try await add(supervisor)
        _ = try await supervisor.grantCredential(CredentialGrantRequest(credential: "gh", machine: "win"))
        _ = try await supervisor.change(.egress(.mode(.open)), of: "win")
        #expect(try await library.machine(named: "win").egressPolicy.mode == .open)
    }

    @Test func refusesAHostThePolicyDoesNotAllow() async throws {
        let supervisor = makeSupervisor()
        try await machine(supervisor, egress: EgressPolicy(mode: .allowlist, rules: [try EgressRule("github.com")]))
        _ = try await add(supervisor)
        await #expect(throws: ServiceError.credentialHostNotAllowed(host: "api.github.com", machine: "dev")) {
            try await supervisor.grantCredential(CredentialGrantRequest(credential: "gh", machine: "dev"))
        }
        try await machine(supervisor, "shut", egress: .blocked)
        await #expect(throws: ServiceError.credentialHostNotAllowed(host: "api.github.com", machine: "shut")) {
            try await supervisor.grantCredential(CredentialGrantRequest(credential: "gh", machine: "shut"))
        }
    }

    // Every engine run is filtered, Open included.
    @Test func grantsOntoAnOpenEngineMachine() async throws {
        let supervisor = makeSupervisor()
        try await windows()
        _ = try await add(supervisor)
        let summary = try await supervisor.grantCredential(
            CredentialGrantRequest(credential: "gh", machine: "win", lifetime: .always))
        #expect(summary.grants.first?.expiry == .never)
    }

    @Test func grantingAgainRenewsAndKeepsThePlaceholder() async throws {
        let supervisor = makeSupervisor()
        try await machine(supervisor)
        _ = try await add(supervisor)
        let first = try await supervisor.grantCredential(CredentialGrantRequest(credential: "gh", machine: "dev"))
        let again = try await supervisor.grantCredential(
            CredentialGrantRequest(credential: "gh", machine: "dev", lifetime: .untilStop, includesClones: true))
        #expect(again.grants.count == 1 && again.grants[0].placeholder == first.grants[0].placeholder)
        #expect(again.grants[0].expiry == .machineStop && again.grants[0].includesClones)
        #expect(try await events(supervisor, of: "dev").map(\.change) == [.granted, .renewed])
        // A revoke takes the placeholder with it.
        _ = try await supervisor.revokeCredential(named: "gh", from: .machine("dev"))
        let fresh = try await supervisor.grantCredential(CredentialGrantRequest(credential: "gh", machine: "dev"))
        #expect(fresh.grants[0].placeholder != first.grants[0].placeholder)
    }

    @Test func refusesAGrantOutsideItsBoundsOrOfNoCredential() async throws {
        let supervisor = makeSupervisor()
        try await machine(supervisor)
        _ = try await add(supervisor)
        await #expect(throws: ServiceError.self) {
            try await supervisor.grantCredential(
                CredentialGrantRequest(credential: "gh", machine: "dev", lifetime: .duration(seconds: 31 * 86_400)))
        }
        await #expect(throws: ServiceError.noSuchCredential("nope")) {
            try await supervisor.grantCredential(CredentialGrantRequest(credential: "nope", machine: "dev"))
        }
        await #expect(throws: ServiceError.noSuchMachine("ghost")) {
            try await supervisor.grantCredential(CredentialGrantRequest(credential: "gh", machine: "ghost"))
        }
    }

    // Grants come only through the credential requests, whose placeholders osmatesd makes.
    @Test func refusesAGrantAsASettingChange() async throws {
        let supervisor = makeSupervisor()
        try await machine(supervisor)
        let added = try await add(supervisor)
        let grant = CredentialGrant(credential: added.id, expiry: .never)
        for change: MachineSettingChange in [
            .grantCredential(grant), .revokeCredential(added.id),
            .endCredential(added.id, CredentialGrantEnd(at: .now, reason: .expired)),
        ] {
            await #expect(throws: ServiceError.self) { try await supervisor.change(change, of: "dev") }
        }
        #expect(try await library.machine(named: "dev").credentials == nil)
    }

    @Test func revokesOneMachineOrEveryOne() async throws {
        let supervisor = makeSupervisor()
        try await machine(supervisor)
        try await machine(supervisor, "box")
        _ = try await add(supervisor)
        await #expect(throws: ServiceError.credentialNotGranted(credential: "gh", machine: "dev")) {
            try await supervisor.revokeCredential(named: "gh", from: .machine("dev"))
        }
        for machine in ["dev", "box"] {
            _ = try await supervisor.grantCredential(CredentialGrantRequest(credential: "gh", machine: machine))
        }
        let one = try await supervisor.revokeCredential(named: "gh", from: .machine("dev"))
        #expect(one.grants.map(\.machine) == ["box"])
        #expect(try await events(supervisor, of: "dev").map(\.change) == [.granted, .revoked])
        let all = try await supervisor.revokeCredential(named: "gh", from: .all)
        #expect(all.grants.isEmpty)
        #expect(try await library.machine(named: "box").credentials == nil)
    }

    @Test func removingACredentialRevokesItEverywhereFirst() async throws {
        let supervisor = makeSupervisor()
        try await machine(supervisor)
        let added = try await add(supervisor)
        _ = try await supervisor.grantCredential(CredentialGrantRequest(credential: "gh", machine: "dev"))
        let removed = try await supervisor.removeCredential(named: "gh")
        #expect(removed.grants.map(\.machine) == ["dev"])
        #expect(try await library.machine(named: "dev").credentials == nil)
        let left = try await supervisor.credentials()
        #expect(keychain.values[added.id] == nil && left.isEmpty)
    }

    // A new host must pass each granted machine's policy, as a new grant would.
    @Test func aChangeOfHostsChecksTheMachinesItIsGrantedTo() async throws {
        let supervisor = makeSupervisor()
        try await machine(supervisor)
        _ = try await add(supervisor)
        _ = try await supervisor.grantCredential(CredentialGrantRequest(credential: "gh", machine: "dev"))
        let elsewhere = CredentialUse(host: CredentialHost(name: "api.example.com"), place: .basic)
        await #expect(throws: ServiceError.credentialHostNotAllowed(host: "api.example.com", machine: "dev")) {
            try await supervisor.changeCredential(
                named: "gh", CredentialChange(uses: [elsewhere], value: true), value: Self.value)
        }
        let changed = try await supervisor.changeCredential(
            named: "gh", CredentialChange(uses: [Self.web], value: true), value: Data("another-value".utf8))
        #expect(changed.uses == [Self.web] && changed.grants.count == 1)
    }

    @Test func listsEveryCredentialWithItsGrantsAndNoValue() async throws {
        let supervisor = makeSupervisor()
        try await machine(supervisor)
        _ = try await add(supervisor)
        _ = try await add(
            supervisor, "npm", uses: [CredentialUse(host: CredentialHost(name: "registry.npmjs.org"), place: .basic)])
        _ = try await supervisor.grantCredential(CredentialGrantRequest(credential: "gh", machine: "dev"))
        let listed = try await supervisor.credentials()
        #expect(listed.map(\.name) == ["gh", "npm"])
        #expect(listed[0].grants.map(\.machine) == ["dev"] && listed[1].grants.isEmpty)
        let encoded = String(decoding: try JSONEncoder().encode(listed), as: UTF8.self)
        #expect(!encoded.contains("ghp_4f2a9c0e1b7d"))
    }

    // Whoever clones, a clone keeps only the grants made for clones, with their placeholders and ends.
    @Test func clonesKeepOnlyTheGrantsMadeForThem() async throws {
        let supervisor = makeSupervisor()
        try await machine(supervisor)
        _ = try await add(supervisor)
        let other = try await add(
            supervisor, "npm", uses: [CredentialUse(host: CredentialHost(name: "github.com"), place: .basic)])
        _ = try await supervisor.grantCredential(
            CredentialGrantRequest(credential: "gh", machine: "dev", lifetime: .untilStop, includesClones: true))
        _ = try await supervisor.grantCredential(CredentialGrantRequest(credential: "npm", machine: "dev"))
        let source = try await library.machine(named: "dev")
        let kept = try #require(source.credentials?.first { $0.includesClones })
        let clone = try await supervisor.clone(CloneRequest(source: "dev", name: "copy"))
        #expect(clone.credentials == [kept])
        #expect(!(clone.credentials ?? []).contains { $0.credential == other.id })
        let agents = try await supervisor.clone(CloneRequest(source: "dev", name: "agents", creator: "codex"))
        #expect(agents.credentials == [kept])
        // An Open clone on Virtualization.framework runs direct, where no grant works.
        let open = try await supervisor.clone(CloneRequest(source: "dev", name: "open", egress: .open))
        #expect(open.credentials == nil && open.egressPolicy == .open)
    }

    // A grant until the machine stops ends with its run, which a `credential` event says; a suspension keeps it.
    @Test func endsUntilStopGrantsWhenTheMachineStops() async throws {
        let supervisor = makeSupervisor()
        let dev = try await machine(supervisor)
        _ = try await add(supervisor)
        _ = try await supervisor.grantCredential(
            CredentialGrantRequest(credential: "gh", machine: "dev", lifetime: .untilStop))
        _ = try await supervisor.startMachine(named: "dev")
        _ = try await supervisor.checkIn(dev.id, worker: 4242, control: control)
        try await supervisor.report(.running, detail: nil, for: dev.id)
        try await supervisor.report(.stopped, detail: nil, for: dev.id)
        var ended: CredentialGrant?
        for _ in 0..<200 {
            ended = try await library.machine(named: "dev").credentials?.first
            if ended?.ended != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(ended?.ended?.reason == .machineStopped && ended?.isActive(at: .now) == false)
        #expect(
            try await events(supervisor, of: "dev").last
                == CredentialEvent(credential: "gh", change: .ended, reason: .machineStopped))
        let summary = try #require(try await supervisor.credentials().first)
        #expect(summary.grants.first?.active == false)
    }

    // A credential's events are osmatesd's own.
    @Test func aWorkerCannotRecordACredentialEvent() async throws {
        let supervisor = makeSupervisor()
        let dev = try await machine(supervisor)
        _ = try await supervisor.startMachine(named: "dev")
        _ = try await supervisor.checkIn(dev.id, worker: 4242, control: control)
        await #expect(throws: ServiceError.self) {
            try await supervisor.record(.credential(CredentialEvent(credential: "gh", change: .granted)), for: dev.id)
        }
    }

    @Test func aSupervisorWithoutCredentialsSaysSo() async throws {
        let supervisor = VirtualMachineSupervisor(
            networks: networks, launcher: launcher, library: library, hostNetwork: FakeHostNetwork(),
            processes: FakeProcessMonitor(running: [4242]), processIdentifier: 100, version: "1.0")
        await #expect(throws: ServiceError.self) { try await supervisor.credentials() }
    }
}
