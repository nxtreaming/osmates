import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

@Suite struct VirtualMachineSupervisorTests {
    let networks = FakeNetworkProvider()
    let launcher = FakeWorkerLauncher()

    func makeSupervisor() -> VirtualMachineSupervisor {
        VirtualMachineSupervisor(networks: networks, launcher: launcher, processIdentifier: 100, version: "1.0")
    }

    @Test func startLaunchesAWorkerAndReportsStarting() async throws {
        let supervisor = makeSupervisor()
        let spec = Fixtures.spec()

        let status = try await supervisor.start(spec)

        #expect(status.state == .starting)
        #expect(launcher.launched == [spec.id])
    }

    @Test func rejectsAnInvalidSpecWithoutLaunching() async {
        let supervisor = makeSupervisor()
        var spec = Fixtures.spec()
        spec.cpuCount = 0

        await #expect(throws: ServiceError.self) { try await supervisor.start(spec) }
        #expect(launcher.launched.isEmpty)
    }

    @Test func rejectsStartingAMachineThatIsAlreadyRunning() async throws {
        let supervisor = makeSupervisor()
        let spec = Fixtures.spec()
        _ = try await supervisor.start(spec)

        await #expect(throws: ServiceError.alreadyRunning(spec.id)) { try await supervisor.start(spec) }
    }

    @Test func marksTheMachineFailedWhenTheWorkerCannotLaunch() async throws {
        let supervisor = makeSupervisor()
        launcher.fail(with: TestFailure())
        let spec = Fixtures.spec()

        await #expect(throws: ServiceError.self) { try await supervisor.start(spec) }
        #expect(try await supervisor.virtualMachines().first?.state == .failed)
    }

    @Test func checkInRecordsTheWorkerAndReturnsTheSpec() async throws {
        let supervisor = makeSupervisor()
        let spec = Fixtures.spec()
        _ = try await supervisor.start(spec)

        let assignment = try await supervisor.checkIn(spec.id, worker: 4242)

        #expect(assignment.spec == spec)
        #expect(assignment.sharedNetwork == nil)
        #expect(networks.acquired.isEmpty)
        #expect(try await supervisor.virtualMachines().first?.workerProcessIdentifier == 4242)
    }

    @Test func checkInLeasesTheSharedNetworkForADaemonOwnedNetwork() async throws {
        let supervisor = makeSupervisor()
        let spec = Fixtures.sharedNetworkSpec()
        _ = try await supervisor.start(spec)

        let assignment = try await supervisor.checkIn(spec.id, worker: 4242)

        #expect(assignment.sharedNetwork?.networkName == "lab")
        #expect(networks.acquired.map(\.name) == ["lab"])
        #expect(try await supervisor.status().sharedNetworks == ["lab"])
    }

    @Test func checkInReportsAnUnavailableNetwork() async throws {
        let supervisor = makeSupervisor()
        networks.fail(with: TestFailure())
        let spec = Fixtures.sharedNetworkSpec()
        _ = try await supervisor.start(spec)

        await #expect(throws: ServiceError.networkUnavailable("simulated failure")) {
            try await supervisor.checkIn(spec.id, worker: 4242)
        }
    }

    @Test func rejectsCheckInForAnUnknownMachine() async {
        let supervisor = makeSupervisor()
        let id = VirtualMachineID()

        await #expect(throws: ServiceError.unknownMachine(id)) { try await supervisor.checkIn(id, worker: 1) }
    }

    @Test func recordsReportedStates() async throws {
        let supervisor = makeSupervisor()
        let spec = Fixtures.spec()
        _ = try await supervisor.start(spec)
        _ = try await supervisor.checkIn(spec.id, worker: 4242)

        try await supervisor.report(.running, detail: nil, for: spec.id)

        #expect(try await supervisor.virtualMachines().first?.state == .running)
    }

    @Test func marksAMachineFailedWhenItsWorkerExits() async throws {
        let supervisor = makeSupervisor()
        let spec = Fixtures.spec()
        _ = try await supervisor.start(spec)
        _ = try await supervisor.checkIn(spec.id, worker: 4242)
        try await supervisor.report(.running, detail: nil, for: spec.id)

        launcher.exit(4242)

        let status = try #require(try await supervisor.virtualMachines().first)
        #expect(status.state == .failed)
        #expect(status.detail != nil)
    }

    @Test func stopAsksTheWorkerToQuit() async throws {
        let supervisor = makeSupervisor()
        let spec = Fixtures.spec()
        _ = try await supervisor.start(spec)
        _ = try await supervisor.checkIn(spec.id, worker: 4242)

        try await supervisor.stop(spec.id)

        #expect(launcher.terminated == [4242])
        #expect(try await supervisor.virtualMachines().first?.state == .stopping)
    }

    @Test func cannotStopAMachineWhoseWorkerHasNotCheckedIn() async throws {
        let supervisor = makeSupervisor()
        let spec = Fixtures.spec()
        _ = try await supervisor.start(spec)

        await #expect(throws: ServiceError.workerNotReady(spec.id)) { try await supervisor.stop(spec.id) }
    }

    @Test func allowsRestartingAMachineThatHasStopped() async throws {
        let supervisor = makeSupervisor()
        let spec = Fixtures.spec()
        _ = try await supervisor.start(spec)
        _ = try await supervisor.checkIn(spec.id, worker: 4242)
        try await supervisor.report(.stopped, detail: nil, for: spec.id)

        let status = try await supervisor.start(spec)

        #expect(status.state == .starting)
        #expect(launcher.launched == [spec.id, spec.id])
    }
}
