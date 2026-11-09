import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Synchronization
import Testing

// A running machine's grants reach its worker as routes before the change is recorded, and its proxy's records reach
// the worker's log; only its own worker admits a flow (ADR-0160 points 5, 10 and 12).
@Suite(.timeLimit(.minutes(1))) struct SupervisorCredentialProxyTests {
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
    static let web = CredentialUse(host: CredentialHost(name: "github.com"), place: .basic)
    static let allowlist = EgressPolicy(mode: .allowlist, rules: [try! EgressRule("preset:github")])
    static let gateway = IPAddress("192.168.64.1")!

    init() {
        library = .fake(store: store)
        credentials = CredentialLibrary(store: keychain)
    }

    func makeSupervisor(brokerNow: @escaping @Sendable () -> Date = { .now }) async -> VirtualMachineSupervisor {
        let supervisor = VirtualMachineSupervisor(
            networks: networks, launcher: launcher, library: library, hostNetwork: FakeHostNetwork(),
            processes: FakeProcessMonitor(running: [4242]), processIdentifier: 100, version: "1.0",
            timing: VirtualMachineSupervisor.Timing(rejoinGrace: .milliseconds(50), stopTimeout: .milliseconds(300)),
            credentials: credentials)
        let broker = CredentialBroker(
            proxy: proxy, credentials: credentials, now: brokerNow,
            sleep: { _ in try await Task.sleep(for: .seconds(3600)) })
        await supervisor.serveCredentials(with: broker)
        return supervisor
    }

    // A running library machine whose worker took its network: the gateway the leaf names.
    @discardableResult
    func running(_ supervisor: VirtualMachineSupervisor) async throws -> MachineConfiguration {
        var request = MachineRequest(
            name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30)
        request.egress = Self.allowlist
        let dev = try await supervisor.createMachine(request)
        _ = try await supervisor.startMachine(named: "dev")
        _ = try await supervisor.checkIn(dev.id, worker: 4242, control: control)
        try await supervisor.report(.running, detail: nil, for: dev.id)
        #expect(try await supervisor.credentialRoutes(gateway: Self.gateway, worker: 4242, for: dev.id) == nil)
        return dev
    }

    func add(_ supervisor: VirtualMachineSupervisor, _ name: String = "gh", uses: [CredentialUse] = [api, web])
        async throws
    {
        _ = try await supervisor.addCredential(CredentialRequest(name: name, uses: uses), value: Self.value)
    }

    func eventually(_ condition: () async throws -> Bool) async throws {
        for _ in 0..<300 {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("the condition never held")
    }

    @Test func aGrantReachesTheRunningWorker() async throws {
        let supervisor = await makeSupervisor()
        let dev = try await running(supervisor)
        try await add(supervisor)
        _ = try await supervisor.grantCredential(CredentialGrantRequest(credential: "gh", machine: "dev"))
        let routes = try #require(control.credentialRoutes.withLock { $0.last } ?? nil)
        #expect(routes.hosts.map(\.name) == ["api.github.com", "github.com"])
        #expect(routes.port == proxy.listener(of: dev.id)?.port)
        #expect(proxy.plans.last?.entries.first?.value == Self.value)
        #expect(proxy.plans.last?.gateway == Self.gateway)
    }

    @Test func aWorkerThatRefusesLeavesNoGrantAndThePlanBeforeIt() async throws {
        let supervisor = await makeSupervisor()
        let dev = try await running(supervisor)
        try await add(supervisor)
        try await add(supervisor, "api", uses: [Self.api])
        _ = try await supervisor.grantCredential(CredentialGrantRequest(credential: "gh", machine: "dev"))
        control.credentialRoutesRefusal.withLock { $0 = .workerNotReady(dev.id) }
        await #expect(throws: ServiceError.self) {
            try await supervisor.grantCredential(CredentialGrantRequest(credential: "api", machine: "dev"))
        }
        #expect(try await library.machine(named: "dev").grants.count == 1)
        #expect(proxy.plans.last?.entries.map(\.name) == ["gh"])
    }

    @Test func aRevokeOfTheLastGrantStopsTheListener() async throws {
        let supervisor = await makeSupervisor()
        let dev = try await running(supervisor)
        try await add(supervisor)
        _ = try await supervisor.grantCredential(CredentialGrantRequest(credential: "gh", machine: "dev"))
        _ = try await supervisor.revokeCredential(named: "gh", from: .machine("dev"))
        #expect(control.credentialRoutes.withLock { $0.last } == .some(nil))
        #expect(proxy.stops == [dev.id])
    }

    @Test func aPolicyThatDropsAHostDropsItsRoute() async throws {
        let supervisor = await makeSupervisor()
        try await running(supervisor)
        try await add(supervisor)
        _ = try await supervisor.grantCredential(CredentialGrantRequest(credential: "gh", machine: "dev"))
        let narrower = EgressPolicy(mode: .allowlist, rules: [try EgressRule("github.com")])
        _ = try await supervisor.change(.egress(.replace(narrower)), of: "dev", narrowingOnly: false)
        let routes = try #require(control.credentialRoutes.withLock { $0.last } ?? nil)
        #expect(routes.hosts == [CredentialHost(name: "github.com")])
    }

    @Test func aChangedCredentialIsServedAgainWhileTheMachineRuns() async throws {
        let supervisor = await makeSupervisor()
        try await running(supervisor)
        try await add(supervisor)
        _ = try await supervisor.grantCredential(CredentialGrantRequest(credential: "gh", machine: "dev"))
        let rotated = Data("ghp_7c1e5b3a9d2f".utf8)
        _ = try await supervisor.changeCredential(named: "gh", CredentialChange(value: true), value: rotated)
        #expect(proxy.plans.last?.entries.first?.value == rotated)
        let again = Data("ghp_0b8d6f4e2c1a".utf8)
        _ = try await supervisor.changeCredential(
            named: "gh", CredentialChange(uses: [Self.web], value: true), value: again)
        #expect(proxy.plans.last?.entries.first?.uses == [Self.web])
        #expect(proxy.plans.last?.entries.first?.value == again)
        let routes = try #require(control.credentialRoutes.withLock { $0.last } ?? nil)
        #expect(routes.hosts == [Self.web.host])
    }

    @Test func onlyTheMachinesWorkerAdmitsAFlow() async throws {
        let supervisor = await makeSupervisor()
        let dev = try await running(supervisor)
        try await add(supervisor)
        _ = try await supervisor.grantCredential(CredentialGrantRequest(credential: "gh", machine: "dev"))
        await #expect(throws: ServiceError.self) {
            try await supervisor.admitCredentialFlow(sourcePort: 50_000, host: Self.api.host, worker: 9999, for: dev.id)
        }
        try await supervisor.admitCredentialFlow(sourcePort: 50_001, host: Self.api.host, worker: 4242, for: dev.id)
        #expect(proxy.admissions.map(\.sourcePort) == [50_001])
        await #expect(throws: ServiceError.self) {
            try await supervisor.credentialRoutes(gateway: Self.gateway, worker: 9999, for: dev.id)
        }
        await #expect(throws: ServiceError.self) {
            try await supervisor.credentialRoutes(gateway: IPAddress("127.0.0.1")!, worker: 4242, for: dev.id)
        }
    }

    @Test func theListenerEndsWithTheRun() async throws {
        let supervisor = await makeSupervisor()
        let dev = try await running(supervisor)
        try await add(supervisor)
        _ = try await supervisor.grantCredential(CredentialGrantRequest(credential: "gh", machine: "dev"))
        try await supervisor.report(.stopped, detail: nil, for: dev.id)
        try await eventually { proxy.stops == [dev.id] }
    }

    @Test func aTimedGrantThatEndedIsRecordedWithAnEvent() async throws {
        let supervisor = await makeSupervisor(brokerNow: { .now.addingTimeInterval(2 * 86_400) })
        try await running(supervisor)
        try await add(supervisor)
        _ = try await supervisor.grantCredential(CredentialGrantRequest(credential: "gh", machine: "dev"))
        try await eventually { try await library.machine(named: "dev").grants.first?.ended != nil }
        #expect(try await library.machine(named: "dev").grants.first?.ended?.reason == .expired)
        let events = try await supervisor.events(after: nil, of: "dev", waiting: .zero).compactMap { event in
            if case .credential(let credential) = event.kind { credential } else { nil }
        }
        #expect(events.last == CredentialEvent(credential: "gh", change: .ended, reason: .expired))
    }

    @Test func theProxysRecordsReachTheWorker() async throws {
        let supervisor = await makeSupervisor()
        let dev = try await running(supervisor)
        try await add(supervisor)
        _ = try await supervisor.grantCredential(CredentialGrantRequest(credential: "gh", machine: "dev"))
        proxy.send(
            CredentialExchange(
                machine: dev.id, host: Self.api.host, method: "GET", path: "/user", status: 403,
                outcome: .refused(.grantEnded)))
        try await eventually { !control.notedEgress.withLock { $0.isEmpty } }
        let record = try #require(control.notedEgress.withLock { $0.first?.first })
        #expect(record.type == .credential)
        #expect(record.decision == .refused)
        #expect(record.reason == .grantEnded)
        #expect(record.name == "api.github.com")
    }
}
