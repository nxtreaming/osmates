import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// ADR-0033 point 7: a run's job ends once its clone has left the library, and past the stop's bounds names the clone.
@Suite(.timeLimit(.minutes(1))) struct DisposableRunDiscardTests {
    let launcher = FakeWorkerLauncher()
    let store = FakeMachineStore()
    let control = FakeMachineControl(guest: FakeGuestAgent { _ in GuestCommandResult(exitCode: 0) })

    func queue(
        _ timing: VirtualMachineSupervisor.Timing = VirtualMachineSupervisor.Timing(
            rejoinGrace: .milliseconds(10))
    ) -> (VirtualMachineSupervisor, JobQueue) {
        let supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: launcher, library: .fake(store: store),
            hostNetwork: FakeHostNetwork(), processes: FakeProcessMonitor(), processIdentifier: 1, version: "1",
            timing: timing)
        return (
            supervisor,
            JobQueue(
                service: supervisor, output: FakeJobOutputStore(), host: FakeHostFileSystem(),
                startTimeout: .seconds(5))
        )
    }

    // The run's clone of `base`, checked in and running.
    func run(_ program: String = "true", on supervisor: VirtualMachineSupervisor, in jobs: JobQueue) async throws
        -> (JobStatus, VirtualMachineID)
    {
        let base = MachineConfiguration(
            name: "base", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30,
            network: .nat(macAddress: MACAddress.randomLocallyAdministered()), account: GuestAccount(user: "ana"))
        try await store.update(base)
        let job = try await jobs.startJob(.run(RunRequest(source: "base", process: GuestProcessRequest([program]))))
        var clone: VirtualMachineID?
        for _ in 0..<1000 {
            clone = launcher.launched.first { $0 != base.id }
            if clone != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let id = try #require(clone, "no clone started")
        _ = try await supervisor.checkIn(id, worker: 21, control: control)
        try await supervisor.report(.running, detail: nil, for: id)
        return (job, id)
    }

    func eventually(_ condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !(try await condition()), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await condition())
    }

    @Test func aRunEndsOnceItsCloneIsDeleted() async throws {
        let (supervisor, jobs) = queue()
        let (job, clone) = try await run(on: supervisor, in: jobs)
        try await eventually { control.powerOffCount > 0 }
        #expect(control.stopCount == 0, "nothing of the guest is kept: turned off, not shut down")

        try await Task.sleep(for: .milliseconds(300))
        #expect(try await jobs.job(job.id, waiting: .zero).state == .running, "its clone has not stopped yet")
        #expect(await store.configurations[clone] != nil)

        try await supervisor.report(.stopped, detail: nil, for: clone)
        launcher.exit(21)
        let ended = try await jobs.job(job.id, waiting: .seconds(20))

        #expect(ended.state == .succeeded, "\(String(describing: ended.failure))")
        #expect(await store.configurations[clone] == nil, "the clone was gone when the job ended")
        #expect(ended.steps?.last?.step == .delete)
        #expect(ended.steps?.last?.problem == nil)
    }

    // The stop is forced past its bound and the clone still does not end.
    @Test func aCloneThatDoesNotStopIsTheDeleteStepsProblem() async throws {
        let (supervisor, jobs) = queue(
            VirtualMachineSupervisor.Timing(
                rejoinGrace: .milliseconds(10), workerExit: .milliseconds(100), powerOffTimeout: .milliseconds(100),
                forceQuitTimeout: .milliseconds(100), stopTimeout: .milliseconds(300),
                turnOffWait: .milliseconds(100)))
        let (job, clone) = try await run(on: supervisor, in: jobs)

        let ended = try await jobs.job(job.id, waiting: .seconds(20))

        #expect(ended.state == .succeeded, "the program's run stands")
        let delete = try #require(ended.steps?.last)
        #expect(delete.step == .delete)
        let problem = try #require(delete.problem, "\(ended)")
        #expect(problem.hasPrefix("base-run-"), "\(problem)")
        #expect(problem.contains(" could not be stopped and deleted: it did not stop within "), "\(problem)")
        #expect(control.powerOffCount == 1, "the clone was turned off at once")
        #expect(await store.configurations[clone] != nil)
    }

    // A cancelled run leaves its clone's stop to go on: the cancel cuts neither the power-off nor the worker short.
    @Test func aCancelledRunDoesNotWaitForItsClone() async throws {
        let (supervisor, jobs) = queue()
        control.guest.endless = ["sleep"]
        let (job, clone) = try await run("sleep", on: supervisor, in: jobs)
        try await eventually { control.guest.startedProcesses.count == 1 }

        try await jobs.cancelJob(job.id)

        #expect(try await jobs.job(job.id, waiting: .seconds(20)).state == .cancelled)
        #expect(control.powerOffCount == 1)
        #expect(launcher.forceTerminated.isEmpty, "a worker that turned its machine off is not force-quit")
        #expect(await store.configurations[clone] != nil, "the job ended before its clone")
        try await supervisor.report(.stopped, detail: nil, for: clone)
        launcher.exit(21)
        try await eventually { await store.configurations[clone] == nil }
    }
}
