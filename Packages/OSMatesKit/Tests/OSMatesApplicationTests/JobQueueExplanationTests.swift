import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

// ADR-0104: a job's failure is its explanation, as osmatesd recorded it; a start's wait in line is its progress, and
// its time to start counts from its launch.
@Suite(.timeLimit(.minutes(1))) struct JobQueueExplanationTests {
    let world = UpdateWorld()
    let jobs: JobQueue

    init() {
        jobs = JobQueue(
            service: world.supervisor, output: FakeJobOutputStore(), host: world.files,
            startTimeout: .milliseconds(400))
    }

    func macOS(_ name: String) async throws -> MachineConfiguration {
        var machine = MachineConfiguration(
            name: name, operatingSystem: .macOS, cpuCount: 2, memorySize: 4 << 30, diskSize: 64 << 30,
            network: .nat(macAddress: MACAddress.randomLocallyAdministered()),
            display: DisplaySpec(width: 1920, height: 1200, scale: 2), account: GuestAccount(user: "ana"))
        machine.lastBuild = FakeInstalledApp.a
        try await world.store.update(machine)
        return machine
    }

    func start(_ name: String, queue: Bool) async throws -> JobStatus {
        try await jobs.startJob(.startMachine(name: name, readiness: .running, options: StartOptions(queue: queue)))
    }

    @Test func aRefusedStartFailsWithItsExplanation() async throws {
        let (mac1, mac2) = (try await macOS("mac1"), try await macOS("mac2"))
        _ = try await world.run(mac1, worker: 7)
        _ = try await world.run(mac2, worker: 8)
        _ = try await macOS("mac3")

        let failed = try await jobs.job(try await start("mac3", queue: false).id, waiting: .seconds(10))

        #expect(failed.state == .failed)
        #expect(failed.failure?.explanation.code == "macOSMachineLimit")
        #expect(failed.failure?.explanation.kind == .temporary)
        #expect(failed.failure?.explanation.code != "launchFailed")
    }

    @Test func aQueuedStartReportsItsWaitAndItsTimeCountsFromItsLaunch() async throws {
        let (mac1, mac2) = (try await macOS("mac1"), try await macOS("mac2"))
        _ = try await world.run(mac1, worker: 7)
        _ = try await world.run(mac2, worker: 8)
        let mac3 = try await macOS("mac3")
        let job = try await start("mac3", queue: true)

        try await Task.sleep(for: .milliseconds(800))
        let waiting = try await jobs.job(job.id, waiting: .zero)
        #expect(waiting.state == .running, "the wait in line is not its time to start")
        #expect(waiting.progress?.message.description.hasPrefix("Waiting for mac1 or mac2 to stop") == true)

        try await world.supervisor.report(.stopped, detail: nil, for: mac1.id)
        try await eventually(timeout: .seconds(20)) { world.launcher.launched.contains(mac3.id) }
        let ended = try await jobs.job(job.id, waiting: .seconds(10))
        #expect(ended.state == .failed, "it never reported running")
        #expect(ended.failure?.explanation.problem.description.hasPrefix("mac3 is starting") == true)
    }

    @Test func aFailureOfAnyKindKeepsItsCode() async throws {
        let job = try await jobs.startJob(
            .execute(machine: "nope", process: GuestProcessRequest(["true"]), input: nil))
        let failed = try await jobs.job(job.id, waiting: .seconds(10))

        #expect(failed.failure?.explanation.code == "noSuchMachine")
        let detail = AuditDetail.jobEnd(failed)
        #expect(detail["failureCode"] == "noSuchMachine" && detail["failure"] == nil)
    }
}
