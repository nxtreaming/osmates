import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// What a granted guest sees: placeholders in the programs OSMates starts, its grants in `vm info` without a value, the
// authority trusted when the person asks and removed only once no grant is left, and no grant in an agent sandbox
// (ADR-0160 points 4, 7 and 11).
@Suite(.timeLimit(.minutes(1))) struct SupervisorCredentialGuestTests {
    let networks = FakeNetworkProvider()
    let launcher = FakeWorkerLauncher()
    let control = FakeMachineControl()
    let store = FakeMachineStore()
    let keychain = FakeCredentialStore()
    let proxy = FakeCredentialProxy()
    let library: MachineLibrary
    let credentials: CredentialLibrary
    static let value = Data("ghp_4f2a9c0e1b7d".utf8)
    static let api = CredentialUse(
        host: CredentialHost(name: "api.github.com"), place: .header(field: "Authorization", prefix: "Bearer "))
    static let allowlist = EgressPolicy(mode: .allowlist, rules: [try! EgressRule("preset:github")])
    static let gateway = IPAddress("192.168.64.1")!

    init() {
        library = .fake(store: store)
        credentials = CredentialLibrary(store: keychain)
    }

    func makeSupervisor() async -> VirtualMachineSupervisor {
        let supervisor = VirtualMachineSupervisor(
            networks: networks, launcher: launcher, library: library, hostNetwork: FakeHostNetwork(),
            processes: FakeProcessMonitor(running: [4242]), processIdentifier: 100, version: "1.0",
            timing: VirtualMachineSupervisor.Timing(rejoinGrace: .milliseconds(50), stopTimeout: .milliseconds(300)),
            credentials: credentials)
        let broker = CredentialBroker(
            proxy: proxy, credentials: credentials, sleep: { _ in try await Task.sleep(for: .seconds(3600)) })
        await supervisor.serveCredentials(with: broker)
        return supervisor
    }

    func machine(_ supervisor: VirtualMachineSupervisor) async throws -> MachineConfiguration {
        var request = MachineRequest(
            name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30)
        request.egress = Self.allowlist
        return try await supervisor.createMachine(request)
    }

    func running(_ supervisor: VirtualMachineSupervisor) async throws -> MachineConfiguration {
        let dev = try await machine(supervisor)
        _ = try await supervisor.startMachine(named: "dev")
        _ = try await supervisor.checkIn(dev.id, worker: 4242, control: control)
        try await supervisor.report(.running, detail: nil, for: dev.id)
        _ = try await supervisor.credentialRoutes(gateway: Self.gateway, worker: 4242, for: dev.id)
        return dev
    }

    func grant(_ supervisor: VirtualMachineSupervisor, variable: String? = "GH_TOKEN") async throws -> CredentialGrant {
        _ = try await supervisor.addCredential(
            CredentialRequest(name: "gh", uses: [Self.api], variable: variable), value: Self.value)
        _ = try await supervisor.grantCredential(CredentialGrantRequest(credential: "gh", machine: "dev"))
        return try #require(try await library.machine(named: "dev").credentials?.first)
    }

    func start(_ supervisor: VirtualMachineSupervisor, _ id: VirtualMachineID, _ environment: [String: String] = [:])
        async throws -> [String: String]
    {
        let process = GuestProcessID.makeProcess()
        _ = try await supervisor.guest(
            .startProcess(GuestProcessRequest(["env"], environment: environment), id: process, again: false), in: id)
        return try #require(control.guest.request(of: process)).environment
    }

    @Test func programsFindThePlaceholderAndTheAuthorityFile() async throws {
        let supervisor = await makeSupervisor()
        let dev = try await running(supervisor)
        #expect(try await start(supervisor, dev.id, ["LANG": "C"]) == ["LANG": "C"])
        let grant = try await grant(supervisor)
        #expect(
            try await start(supervisor, dev.id, ["LANG": "C"])
                == ["LANG": "C", "GH_TOKEN": grant.placeholder, "NODE_EXTRA_CA_CERTS": "/etc/osmates/authority.pem"])
        #expect(try await start(supervisor, dev.id, ["GH_TOKEN": "mine"])["GH_TOKEN"] == "mine")

        _ = try await supervisor.revokeCredential(named: "gh", from: .machine("dev"))
        #expect(try await start(supervisor, dev.id) == [:])
    }

    @Test func vmInfoShowsTheGrantWithoutTheValue() async throws {
        let supervisor = await makeSupervisor()
        let dev = try await running(supervisor)
        let grant = try await grant(supervisor)
        let info = try await supervisor.info(of: "dev", includingSpace: false)
        let listed = try #require(info.credentials?.first)
        #expect(listed.name == "gh" && listed.variable == "GH_TOKEN")
        #expect(listed.grants.map(\.placeholder) == [grant.placeholder] && listed.grants.map(\.machineID) == [dev.id])
        let encoded = String(decoding: try JSONEncoder().encode(info), as: UTF8.self)
        #expect(!encoded.contains("ghp_4f2a9c0e1b7d"))
    }

    @Test func thePersonsTrustAsksTheGuestWithApproval() async throws {
        let supervisor = await makeSupervisor()
        _ = try await running(supervisor)
        control.guest.answerTrust(.awaitingApproval)
        #expect(try await supervisor.trustCredentialAuthority(on: "dev", remove: false) == .awaitingApproval)
        #expect(
            control.guest.trustRequests.last
                == .install(authority: FakeCredentialProxy.authority.certificate, approve: true))

        control.guest.answerTrust(failure: .guestFeatureUnavailable("the guest has neither tool"))
        await #expect(
            throws: ServiceError.credentialTrustUnavailable(machine: "dev", reason: "the guest has neither tool")
        ) {
            try await supervisor.trustCredentialAuthority(on: "dev", remove: false)
        }
    }

    @Test func theAuthorityGoesOnlyOnceNoGrantIsLeft() async throws {
        let supervisor = await makeSupervisor()
        _ = try await running(supervisor)
        _ = try await grant(supervisor)
        await #expect(throws: ServiceError.credentialsStillGranted(machine: "dev")) {
            try await supervisor.trustCredentialAuthority(on: "dev", remove: true)
        }
        #expect(!control.guest.trustRequests.contains(.remove))
        _ = try await supervisor.revokeCredential(named: "gh", from: .all)
        #expect(try await supervisor.trustCredentialAuthority(on: "dev", remove: true) == .removed)
        #expect(control.guest.trustRequests.last == .remove)
    }

    // An agent sandbox starts with no credential of the person's, even one granted for clones.
    @Test func anAgentSandboxKeepsNoGrant() async throws {
        let supervisor = await makeSupervisor()
        _ = try await machine(supervisor)
        _ = try await supervisor.addCredential(CredentialRequest(name: "gh", uses: [Self.api]), value: Self.value)
        _ = try await supervisor.grantCredential(
            CredentialGrantRequest(credential: "gh", machine: "dev", lifetime: .always, includesClones: true))
        var request = CloneRequest(source: "dev", name: "sandbox")
        request.preset = .agentSandbox
        let sandbox = try await supervisor.cloneMachine(request)
        #expect(sandbox.credentials == nil)
        let copy = try await supervisor.cloneMachine(CloneRequest(source: "dev", name: "copy"))
        #expect(copy.credentials?.count == 1)
    }
}
