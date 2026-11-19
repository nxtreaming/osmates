import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// ADR-0104: a throwaway run of a macOS machine waits in line with `queue`, its time to start counting from the clone's
// launch; without it, the refusal names the source, whose clone no start can take.
@Suite(.timeLimit(.minutes(1))) struct DisposableRunQueueTests {
    let launcher = FakeWorkerLauncher()
    let store = FakeMachineStore()
    let control = FakeMachineControl(guest: FakeGuestAgent { _ in GuestCommandResult(exitCode: 0) })
    let processes = FakeProcessMonitor()
    let supervisor: VirtualMachineSupervisor
    let jobs: JobQueue

    init() {
        supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: launcher, library: .fake(store: store),
            hostNetwork: FakeHostNetwork(), processes: processes, processIdentifier: 1, version: "1",
            timing: VirtualMachineSupervisor.Timing(rejoinGrace: .milliseconds(10)))
        jobs = JobQueue(
            service: supervisor, output: FakeJobOutputStore(), host: FakeHostFileSystem(), startTimeout: .seconds(1))
    }

    func macOS(_ name: String) async throws -> MachineConfiguration {
        let machine = MachineConfiguration(
            name: name, operatingSystem: .macOS, cpuCount: 2, memorySize: 4 << 30, diskSize: 64 << 30,
            network: .nat(macAddress: MACAddress.randomLocallyAdministered()),
            display: DisplaySpec(width: 1280, height: 800), account: GuestAccount(user: "ana"))
        try await store.update(machine)
        return machine
    }

    // mac1 and mac2 run, and base is the stopped macOS machine the run clones.
    func twoRunning() async throws -> MachineConfiguration {
        for (name, worker) in [("mac1", Int32(7)), ("mac2", 8)] {
            let machine = try await macOS(name)
            _ = try await supervisor.startMachine(named: name)
            _ = try await supervisor.checkIn(machine.id, worker: worker, control: control)
            try await supervisor.report(.running, detail: nil, for: machine.id)
        }
        return try await macOS("base")
    }

    func run(queue: Bool) async throws -> JobStatus {
        try await jobs.startJob(
            .run(RunRequest(source: "base", process: GuestProcessRequest(["true"]), queue: queue)))
    }

    func clone() async throws -> MachineDetails? {
        try await supervisor.library().machines.compactMap(\.configuration).first { $0.name.hasPrefix("base-run-") }
    }

    func eventually(_ condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !(try await condition()), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await condition())
    }

    func waits(_ job: JobStatus) async throws {
        try await eventually {
            let progress = try await jobs.job(job.id, waiting: .zero).progress
            return progress?.message.description.hasPrefix("Waiting for mac1 or mac2") == true
        }
    }

    @Test func aRunThatQueuesWaitsPastItsStartTimeoutThenRuns() async throws {
        _ = try await twoRunning()
        let job = try await run(queue: true)
        try await waits(job)

        try await Task.sleep(for: .seconds(2))

        #expect(try await jobs.job(job.id, waiting: .zero).state == .running, "a wait in line counts for nothing")
        let mac1 = try await supervisor.info(of: "mac1").status.id
        try await supervisor.report(.stopped, detail: nil, for: mac1)
        let id = try #require(try await clone()).id
        try await eventually { launcher.launched.contains(id) }
        _ = try await supervisor.checkIn(id, worker: 21, control: control)
        try await supervisor.stopsWhenAsked(id, by: control, launcher: launcher)
        try await supervisor.report(.running, detail: nil, for: id)
        let ended = try await jobs.job(job.id, waiting: .seconds(20))
        #expect(ended.state == .succeeded, "\(String(describing: ended.failure))")
    }

    @Test func aRunThatDoesNotQueueNamesItsSourceAndOffersNoStart() async throws {
        _ = try await twoRunning()

        let ended = try await jobs.job(try await run(queue: false).id, waiting: .seconds(20))

        #expect(ended.state == .failed)
        let failure = try #require(ended.failure?.explanation)
        #expect(failure.code == "macOSMachineLimit")
        #expect(failure.problem.description.hasPrefix("A clone of base cannot start while mac1 and mac2 run"))
        #expect(failure.actions.isEmpty)
        try await eventually { try await clone() == nil }
    }

    @Test func aCancelDuringTheWaitLeavesTheLineAndDeletesTheClone() async throws {
        _ = try await twoRunning()
        let job = try await run(queue: true)
        try await waits(job)
        let id = try #require(try await clone()).id

        try await jobs.cancelJob(job.id)

        #expect(try await jobs.job(job.id, waiting: .seconds(20)).state == .cancelled)
        try await eventually { try await clone() == nil }
        let mac1 = try await supervisor.info(of: "mac1").status.id
        try await supervisor.report(.stopped, detail: nil, for: mac1)
        try await Task.sleep(for: .milliseconds(300))
        #expect(!launcher.launched.contains(id), "the line hands nothing to it")
    }

    // The osmatesd that runs it owns a run's clone, so its successor ends the clone; nothing watches that owner here
    // (ADR-0124 point 9).
    @Test func aRunsCloneIsOwnedByOsmatesd() async throws {
        let base = MachineConfiguration(
            name: "base", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30,
            network: .nat(macAddress: MACAddress.randomLocallyAdministered()), account: GuestAccount(user: "ana"))
        try await store.update(base)

        _ = try await jobs.startJob(.run(RunRequest(source: "base", process: GuestProcessRequest(["true"]))))

        var clone: MachineDetails?
        try await eventually {
            clone = try await self.clone()
            return clone != nil
        }
        #expect(clone?.owner?.processIdentifier == 1)
        #expect(clone?.ownedByRun == true)
        #expect(processes.watches(of: 1) == 0)
    }
}
