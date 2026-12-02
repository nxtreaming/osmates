import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

// ADR-0104: saved memory that does not load names the build it was saved on and this Mac's, and offers a start from
// the disk; the machine stays suspended until then.
@Suite(.timeLimit(.minutes(1))) struct SuspensionNotRestoredTests {
    let world = UpdateWorld()

    func suspended(savedOn build: String) async throws -> (MachineConfiguration, JobStatus) {
        let machine = try await world.createMachine()
        var suspension = UpdateWorld.suspension
        suspension.hostBuild = build
        await world.store.suspend(machine.id, suspension)
        let job = try await world.jobs.startJob(
            .startMachine(name: "dev", readiness: .running, options: StartOptions()))
        try await eventually(timeout: .seconds(20)) { world.launcher.launched.contains(machine.id) }
        _ = try await world.supervisor.checkIn(machine.id, worker: 7, control: FakeMachineControl())
        try await world.supervisor.report(
            WorkerReport(
                .suspended, detail: "not restored", worker: 7, restoreFailure: "invalid argument",
                suspension: suspension),
            for: machine.id)
        return (machine, try await world.jobs.job(job.id, waiting: .seconds(10)))
    }

    @Test func memorySavedOnAnotherBuildOffersAStartFromTheDisk() async throws {
        let (machine, job) = try await suspended(savedOn: "27.0 (26A428)")

        let status = try await world.supervisor.info(of: "dev").status
        #expect(status.state == .suspended)
        let failure = try #require(status.failure)
        #expect(failure.code == "suspensionNotRestored")
        let problem = failure.problem.description
        #expect(problem.contains("27.0 (26A428)") && problem.contains("27.0.1 (26A434)"))
        #expect(problem.contains("Apple Virtualization") == (machine.engine == .virtualization))
        #expect(failure.actions == [.startFromDisk(machine: "dev")])
        #expect(job.state == .failed && job.failure?.explanation == failure)
        #expect(status.detail?.contains("osmates") == false)
    }

    // The OSMates engine restores memory of its own, so only an Apple Virtualization machine's words name it.
    @Test func onlyAFrameworkMachinesWordsNameTheFramework() {
        func problem(_ engine: VirtualMachineEngineKind) -> String {
            ServiceError.suspensionNotRestored(
                machine: "m", engine: engine, savedOn: "27.0 (26A428)", runningOn: "27.0.1 (26A434)",
                reason: "it differs"
            ).explanation.problem.description
        }
        #expect(
            problem(.virtualization).hasSuffix(
                "Apple Virtualization does not load memory saved before some updates."))
        #expect(problem(.hypervisor).hasSuffix("memory saved before some macOS updates may not load."))
        #expect(!problem(.hypervisor).contains("Apple Virtualization"))
    }

    @Test func memorySavedOnThisBuildOffersAStartAgainFirst() async throws {
        _ = try await suspended(savedOn: "27.0.1 (26A434)")

        let failure = try #require(try await world.supervisor.info(of: "dev").status.failure)
        #expect(
            failure.actions == [
                .start(machine: "dev", withoutNetwork: false, queue: false), .startFromDisk(machine: "dev"),
            ])
    }
}
