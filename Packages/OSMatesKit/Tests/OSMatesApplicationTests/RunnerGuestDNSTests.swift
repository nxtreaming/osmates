import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// A Linux guest whose network reaches past the Mac resolves through its agent: each query goes to the filter, its
// answer back under the query's tag, and the Mac's search domains to the guest at the start and when they change
// (ADR-0015, amended).
@Suite(.timeLimit(.minutes(1))) struct RunnerGuestDNSTests {
    let engine = FakeEngine()
    let host = FakeHostNetwork([IPv4Address(0x0808_0808)])
    let filter = FakeEgressControl()

    func makeRunner(_ coordinator: FakeWorkerCoordinator, spec: VirtualMachineSpec, poll: Duration = .seconds(30))
        -> VirtualMachineRunner
    {
        VirtualMachineRunner(
            id: spec.id, worker: 77, coordinator: coordinator, engine: engine, hostNetwork: host,
            retryDelays: [.milliseconds(20)],
            timing: VirtualMachineRunner.Timing(
                guestAgentWait: .seconds(10), heartbeatInterval: .milliseconds(20),
                heartbeatTimeout: .milliseconds(500), addressWithin: .seconds(5), addressPoll: .milliseconds(10),
                addressRecheck: .milliseconds(20), readinessRecheck: .seconds(30), probeTimeout: .milliseconds(100),
                startNetworkWindow: .zero, uplinkSettle: .milliseconds(10), uplinkPoll: poll,
                guestDNSRetry: .milliseconds(20), guestDNSRefusedRetry: .milliseconds(100)),
            guestAgents: .success(FakeGuestAgent.packages), egress: filter, egressLog: FakeEgressLog())
    }

    static func linux(_ spec: VirtualMachineSpec) -> VirtualMachineSpec {
        var spec = spec
        spec.guestSystem = .linux
        return spec
    }

    func eventually(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !(await condition()), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await condition())
    }

    func running(_ spec: VirtualMachineSpec, poll: Duration = .seconds(30), plan: [FakeGuestDNS.Outcome] = [])
        async throws -> (FakeMachine, Task<Void, Never>)
    {
        engine.dnsPlan = plan
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        let runner = makeRunner(coordinator, spec: spec, poll: poll)
        let run = Task { await runner.run(MachineAssignment(spec: spec)) }
        try await eventually { coordinator.reportedStates.contains(.running) }
        return (try #require(engine.machines.first), run)
    }

    @Test func aQueryGoesToTheFilterAndItsAnswerBackUnderItsTag() async throws {
        host.setSearchDomains(["corp.example"])
        let (machine, run) = try await running(Self.linux(Fixtures.spec()))
        await machine.dns.waitForChannels(1)
        let channel = machine.dns.channels[0]
        await channel.waitForWrites(1)
        #expect(channel.domains == [["corp.example"]])

        let udp = GuestDNSQuery(tag: 1, overTCP: false, message: [0, 7, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0])
        let tcp = GuestDNSQuery(tag: 2, overTCP: true, message: [0, 8, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0])
        channel.ask(udp)
        channel.ask(tcp)
        await channel.waitForWrites(3)
        let answers = channel.answers.sorted { $0.query.tag < $1.query.tag }
        #expect(answers.map(\.query) == [udp, tcp])
        #expect(
            answers.map(\.message) == [
                [0, 7, 0x81, 0, 0, 1, 0, 0, 0, 0, 0, 0], [0, 8, 0x81, 0, 0, 1, 0, 0, 0, 0, 0, 0],
            ])
        #expect(Set(filter.dnsQueries.map(\.overTCP)) == [false, true])

        machine.finish(with: .stopped)
        await run.value
        #expect(channel.isClosed)
    }

    // A VPN that adds its domain changes the Mac's paths; the guest gets the new list once, and none again unchanged.
    @Test func theMacsSearchDomainsFollowItsPaths() async throws {
        let (machine, run) = try await running(Self.linux(Fixtures.spec()))
        await machine.dns.waitForChannels(1)
        let channel = machine.dns.channels[0]
        await channel.waitForWrites(1)

        host.setSearchDomains(["corp.example", "lab.internal"])
        await channel.waitForWrites(2)
        host.moveInternet(to: HostRoute(interface: "utun4", isTunnel: true))
        try await Task.sleep(for: .milliseconds(100))

        #expect(channel.domains == [[], ["corp.example", "lab.internal"]])
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func theDomainsAreReadAgainWithoutAPathChange() async throws {
        let (machine, run) = try await running(Self.linux(Fixtures.spec()), poll: .milliseconds(30))
        await machine.dns.waitForChannels(1)
        let channel = machine.dns.channels[0]
        await channel.waitForWrites(1)
        host.setSearchDomainsQuietly(["corp.example"])
        await channel.waitForWrites(2)
        #expect(channel.domains.last == ["corp.example"])
        machine.finish(with: .stopped)
        await run.value
    }

    // A connection that ends, a refusal and an agent that has yet to answer each get a new open.
    @Test func aConnectionThatEndsOpensAgain() async throws {
        let (machine, run) = try await running(
            Self.linux(Fixtures.spec()),
            plan: [.unreachable, .refused(.agentTooOld), .channel])
        await machine.dns.waitForChannels(1)
        let first = machine.dns.channels[0]
        first.end(throwing: TestFailure())
        await machine.dns.waitForChannels(2)
        #expect(first.isClosed)
        #expect(machine.dns.opens == 4)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func onlyLinuxOnANetworkPastTheMacResolvesThroughItsAgent() async throws {
        let mac = MACAddress.randomLocallyAdministered()
        #expect(VirtualMachineRunner.resolvesThroughAgent(Self.linux(Fixtures.spec())))
        #expect(VirtualMachineRunner.resolvesThroughAgent(Self.linux(Fixtures.sharedNetworkSpec())))
        #expect(
            !VirtualMachineRunner.resolvesThroughAgent(
                Self.linux(
                    Fixtures.spec(
                        network: .vmnet(
                            network: NetworkSpec(name: "lab", mode: .hostOnly), ownership: .daemon, macAddress: mac)))))
        #expect(!VirtualMachineRunner.resolvesThroughAgent(Self.linux(Fixtures.spec(network: nil))))
        var windows = Fixtures.spec()
        windows.guestSystem = .windows
        #expect(!VirtualMachineRunner.resolvesThroughAgent(windows))
        #expect(!VirtualMachineRunner.resolvesThroughAgent(Fixtures.spec()))

        let (machine, run) = try await running(Fixtures.spec())
        try await Task.sleep(for: .milliseconds(100))
        #expect(machine.dns.opens == 0)
        machine.finish(with: .stopped)
        await run.value
    }

    // An engine without the connection is asked once.
    @Test func anEngineWithoutItIsAskedOnce() async throws {
        let (machine, run) = try await running(
            Self.linux(Fixtures.spec()), plan: [.refused(.unavailable)])
        try await Task.sleep(for: .milliseconds(200))
        #expect(machine.dns.opens == 1)
        machine.finish(with: .stopped)
        await run.value
    }
}
