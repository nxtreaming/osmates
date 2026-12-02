import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

// ADR-0093 point 7: jobs go on while osmatesd is outdated, none starts once a drain began, and the plan lists those
// that run with their machine.
@Suite(.timeLimit(.minutes(1))) struct JobQueueUpdateTests {
    let world = UpdateWorld()

    func snapshot(_ machine: String = "dev") async throws -> JobStatus {
        try await world.jobs.startJob(.snapshot(machine: machine, name: nil, includingMemory: false), media: nil)
    }

    @Test func refusesNewJobsWhileDraining() async throws {
        let machine = try await world.createMachine()
        _ = try await world.run(machine)
        world.gate.startDraining()

        await #expect(throws: ServiceError.self) { _ = try await snapshot() }
        #expect(await world.jobs.runningJobs().isEmpty)
    }

    @Test func startsJobsWhileOutdatedBeforeADrain() async throws {
        let machine = try await world.createMachine()
        _ = try await world.run(machine)
        world.update()
        _ = await world.host().identity()

        let job = try await snapshot()
        #expect(try await world.jobs.job(job.id, waiting: .seconds(10)).state == .succeeded)
    }

    @Test func listsRunningJobsWithTheirMachine() async throws {
        let machine = try await world.createMachine()
        let control = try await world.run(machine)
        control.holdScreenshots()
        let job = try await snapshot()
        try await eventually(timeout: .seconds(20)) { control.screenshotsHeld > 0 }

        let running = await world.jobs.runningJobs()

        #expect(running.map(\.id) == [job.id] && running.first?.machine == "dev")
        control.releaseScreenshots()
        try await eventually(timeout: .seconds(20)) { await world.jobs.runningJobs().isEmpty }
    }

    @Test func reportsEndedJobsUnreadUntilTheirStatusIsRead() async throws {
        let machine = try await world.createMachine()
        _ = try await world.run(machine)
        let job = try await snapshot()
        try await eventually(timeout: .seconds(20)) { await world.jobs.runningJobs().isEmpty }

        #expect(await world.jobs.hasUnreadEnded(within: .seconds(10)))
        #expect(!(await world.jobs.hasUnreadEnded(within: .zero)), "past its grace")
        _ = try await world.jobs.job(job.id, waiting: .zero)
        #expect(!(await world.jobs.hasUnreadEnded(within: .seconds(10))))
    }
}
