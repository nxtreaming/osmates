import Foundation
import OSMatesApplication
import OSMatesClients
import OSMatesDomain
import OSMatesTesting
import Testing

// `osmates` shows each step of a job it follows, also one shorter than a job read's 30-second wait (ADR-0031 point 8).
@Suite(.timeLimit(.minutes(1))) struct CommandLineJobFollowerTests {
    let launcher = FakeWorkerLauncher()
    let store = FakeMachineStore()
    let control = FakeMachineControl()
    let supervisor: VirtualMachineSupervisor
    let jobs: JobQueue

    init() {
        supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: launcher, library: .fake(store: store),
            hostNetwork: FakeHostNetwork(), processes: FakeProcessMonitor(), processIdentifier: 1, version: "1",
            timing: VirtualMachineSupervisor.Timing(rejoinGrace: .milliseconds(10)))
        jobs = JobQueue(
            service: supervisor, output: FakeJobOutputStore(), host: FakeHostFileSystem(), startTimeout: .seconds(60))
    }

    // Up to `limit`; the suite's limit ends a wait for what never comes.
    func within(_ limit: Duration, _ condition: () throws -> Bool) async throws -> Bool {
        let deadline = ContinuousClock.now + limit
        while !(try condition()), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        return try condition()
    }

    @Test func aStepShorterThanThirtySecondsIsShown() async throws {
        let machine = try await supervisor.createMachine(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        control.agentSilence = GuestSilence(
            agentSilentFor: .seconds(1), quietFor: .seconds(1), answeredSinceStart: false)
        let job = try await jobs.startJob(.startMachine(name: "dev", readiness: .agent, options: StartOptions()))
        while launcher.launched.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        _ = try await supervisor.checkIn(machine.id, worker: 7, control: control)
        try await supervisor.report(.running, detail: nil, for: machine.id)

        let lines = Locked<[String]>([])
        let follower = Task { [jobs] in
            try await CommandLineJobFollower.follow(job, in: jobs) { line in lines.withLock { $0.append(line) } }
        }
        let waiting = "Waiting for the guest agent of dev"
        #expect(try await within(.seconds(5)) { lines.value.contains(waiting) }, "\(lines.value)")

        await supervisor.recordGuestEvent(
            .windowsDriversInstalling(set: "virtio-win 0.1.302", snapshot: "Before Windows drivers"), for: machine.id,
            name: "dev")
        let installing = "Installing Windows drivers virtio-win 0.1.302 after snapshot \"Before Windows drivers\""
        #expect(try await within(.seconds(5)) { lines.value.contains(installing) }, "\(lines.value)")

        let notInstalled = VirtualMachineEvent.Kind.windowsDriversNotInstalled(reason: "the test", retries: false)
        await supervisor.recordGuestEvent(notInstalled, for: machine.id, name: "dev")
        let ended = notInstalled.text.description
        #expect(try await within(.seconds(5)) { lines.value.last == ended }, "\(lines.value)")

        try await jobs.cancelJob(job.id)
        let cancelled = ContinuousClock.now
        let status = try await follower.value
        #expect(status.state == .cancelled)
        #expect(ContinuousClock.now - cancelled < .seconds(2))
        let shown = lines.value
        #expect(!zip(shown, shown.dropFirst()).contains { $0 == $1 }, "\(shown)")
        let order = [waiting, installing, ended].compactMap { shown.firstIndex(of: $0) }
        #expect(order.count == 3 && order == order.sorted(), "\(shown)")
    }

    @Test func aPercentIsPartOfTheLine() {
        #expect(CommandLineJobFollower.line(JobProgress(fraction: 0.42, message: "Copying x")) == "Copying x (42%)")
        #expect(CommandLineJobFollower.line(JobProgress(message: "Copying x")) == "Copying x")
    }
}
