import Foundation
import OSMatesDomain
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesApplication

// A filtered run asks osmatesd for its credential routes on each network its filter takes, hands them to the filter
// with an admission through its own coordinator, takes the routes osmatesd sets, and logs the proxy's records in every
// mode (ADR-0160 points 5, 10 and 12).
@Suite(.timeLimit(.minutes(1))) struct RunnerCredentialTests {
    let engine = FakeEngine()
    let host = FakeHostNetwork([IPv4Address(0x0808_0808)])
    let filter = FakeEgressControl()
    let log = FakeEgressLog()
    static let logFile = URL(filePath: "/tmp/egress/dev.jsonl")
    static let allowlist = EgressPolicy(mode: .allowlist, rules: [try! EgressRule("api.github.com")])
    static let gateway = IPAddress("192.168.64.1")!
    static let routes = CredentialRoutes(
        port: 49_200, hosts: [CredentialHost(name: "api.github.com")], authority: Data([1]), revocationList: Data([2]))

    static func spec(_ policy: EgressPolicy?) -> VirtualMachineSpec {
        var spec = Fixtures.spec()
        spec.egress = policy
        spec.egressLog = logFile
        return spec
    }

    func eventually(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !(await condition()), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await condition())
    }

    func running(_ spec: VirtualMachineSpec, routes: CredentialRoutes? = routes) async throws
        -> (VirtualMachineRunner, FakeMachine, Task<Void, Never>, FakeWorkerCoordinator)
    {
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        coordinator.credentialRoutesAnswer.withLock { $0 = routes }
        let runner = VirtualMachineRunner(
            id: spec.id, worker: 77, coordinator: coordinator, engine: engine, hostNetwork: host,
            retryDelays: [.milliseconds(20)],
            timing: VirtualMachineRunner.Timing(
                guestAgentWait: .seconds(10), heartbeatInterval: .milliseconds(20),
                heartbeatTimeout: .milliseconds(500), addressWithin: .seconds(5), addressPoll: .milliseconds(10),
                addressRecheck: .milliseconds(20), readinessRecheck: .seconds(30), probeTimeout: .milliseconds(100),
                startNetworkWindow: .zero, lossJoinEvery: .milliseconds(10)),
            guestAgents: .success(FakeGuestAgent.packages), egress: filter, egressLog: log)
        let run = Task { await runner.run(MachineAssignment(spec: spec)) }
        try await eventually { coordinator.reportedStates.contains(.running) }
        return (runner, try #require(engine.machines.first), run, coordinator)
    }

    @Test func asksForRoutesOnEachNetworkAndAdmitsThroughItsCoordinator() async throws {
        let (_, machine, run, coordinator) = try await running(Self.spec(Self.allowlist))
        filter.takeNetwork(gateway: Self.gateway)
        try await eventually { filter.credentialRoutes.last == Self.routes }
        #expect(coordinator.credentialGateways.withLock { $0 } == [Self.gateway])
        try await filter.admit(sourcePort: 51_000, host: CredentialHost(name: "api.github.com"))
        #expect(
            coordinator.admittedFlows.withLock { $0 }
                == [.init(sourcePort: 51_000, host: CredentialHost(name: "api.github.com"), worker: 77)])
        machine.finish(with: .stopped)
        await run.value
        #expect(filter.credentialRoutes.last == .some(nil))
    }

    @Test func takesTheRoutesOsmatesdSets() async throws {
        let (runner, machine, run, _) = try await running(Self.spec(Self.allowlist), routes: nil)
        try await runner.setCredentialRoutes(Self.routes)
        #expect(filter.credentialRoutes.last == Self.routes)
        try await runner.setCredentialRoutes(nil)
        #expect(filter.credentialRoutes.last == .some(nil))
        await #expect(throws: ServiceError.self) {
            try await filter.admit(sourcePort: 51_001, host: CredentialHost(name: "api.github.com"))
        }
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func logsTheProxysRecordsInEveryMode() async throws {
        let spec = Self.spec(nil)
        let (runner, machine, run, _) = try await running(spec)
        let record = EgressRecord.credential(
            host: CredentialHost(name: "api.github.com"), method: "GET", target: "/user", status: 200,
            credentials: ["gh"], decision: .allowed, reason: .credential, bytesOut: 0, bytesIn: 10, redactions: 1,
            misplaced: [], machine: spec.id)
        let other = EgressRecord.credential(
            host: CredentialHost(name: "api.github.com"), method: "GET", target: "/", status: 200, credentials: [],
            decision: .allowed, reason: .credential, bytesOut: 0, bytesIn: 0, redactions: 0, misplaced: [],
            machine: VirtualMachineID())
        try await runner.noteEgress([record, other])
        let logged = log.records(in: Self.logFile).filter { $0.type == .credential }
        #expect(logged.count == 1)
        #expect(logged.first?.credentials == ["gh"])
        #expect(await runner.egressActivity().contains { $0.type == .credential })
        machine.finish(with: .stopped)
        await run.value
    }
}
