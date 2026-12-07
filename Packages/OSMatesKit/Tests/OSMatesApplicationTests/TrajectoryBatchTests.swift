import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

// ADR-0203: a run's limits, judges, entries, and every clone deleted however it ends.
@Suite(.timeLimit(.minutes(1))) struct TrajectoryBatchTests {
    let machines = FakeTrajectoryMachines()
    let entries = FakeTrajectoryEntries()
    let editions = FakeEditionSource(.pro())

    func batch(_ programs: FakeAgentPrograms) -> TrajectoryBatch {
        TrajectoryBatch(
            machines: machines, programs: programs, entries: entries, editions: editions, owner: 4242,
            timing: TrajectoryBatch.Timing(recordingsClose: .seconds(1), poll: .milliseconds(10)))
    }

    func request(count: Int, parallel: Int? = nil, timeout: Duration = .seconds(10)) -> TrajectoryRunRequest {
        TrajectoryRunRequest(
            source: "ubuntu", task: TrajectoryTask(id: "open-files", instruction: "Open Files."), count: count,
            agent: ["/usr/local/bin/agent", "--fast"], workingDirectory: "/work", parallel: parallel,
            folder: "/runs/one", timeout: timeout)
    }

    func plan(_ batch: TrajectoryBatch, _ request: TrajectoryRunRequest, check: Data? = nil) async throws
        -> TrajectoryPlan
    {
        var plan = try await batch.plan(request, check: check)
        plan.names = TrajectoryNames(prefix: "traj-test")
        return plan
    }

    @Test func runsNoMoreAtOnceThanTheLimitsAllow() async throws {
        let programs = FakeAgentPrograms(takes: .milliseconds(50))
        let batch = batch(programs)
        let plan = try await plan(batch, request(count: 5, parallel: 2))
        #expect(plan.concurrent == 2)
        let result = await batch.run(plan)
        #expect(programs.mostAtOnce == 2)
        #expect(machines.mostAtOnce <= 2)
        #expect(result.clones.map(\.clone) == (1...5).map { "traj-test-\($0)" })
        #expect(result.collected == 5)
        #expect(result.passed == 5)
        #expect(Set(machines.deleted) == Set((1...5).map { "traj-test-\($0)" }))
        #expect(machines.existing.isEmpty)
    }

    @Test func countsTheMacsMemoryAndMacOSPlaces() async throws {
        machines.setSource(
            TrajectorySource(name: "ubuntu", system: .macOS, memorySize: 8 << 30, hostMemory: 24 << 30, inUse: 0))
        let batch = batch(FakeAgentPrograms())
        #expect(try await plan(batch, request(count: 6)).concurrent == 2)
        machines.setSource(
            TrajectorySource(name: "ubuntu", system: .linux, memorySize: 8 << 30, hostMemory: 24 << 30, inUse: 8 << 30))
        // 24 GiB less 4 for the Mac and 8 in use leave one 8 GiB clone.
        #expect(try await plan(batch, request(count: 6)).concurrent == 1)
        machines.setSource(
            TrajectorySource(name: "ubuntu", system: .linux, memorySize: 32 << 30, hostMemory: 24 << 30, inUse: 0))
        #expect(try await plan(batch, request(count: 6)).concurrent == 1)
    }

    @Test func givesTheAgentItsCloneAndTask() async throws {
        let programs = FakeAgentPrograms()
        let batch = batch(programs)
        _ = await batch.run(try await plan(batch, request(count: 1)))
        let run = try #require(programs.runs.first)
        #expect(run.command == ["/usr/local/bin/agent", "--fast"])
        #expect(run.folder == "/work")
        #expect(run.output == "/runs/one/traj-test-1/agent/stdout.txt")
        #expect(run.environment["OSMATES_MACHINE"] == "traj-test-1")
        #expect(run.environment["OSMATES_TASK"] == "Open Files.")
        #expect(run.environment["OSMATES_TASK_ID"] == "open-files")
        #expect(run.environment["OSMATES_TRAJECTORY_FOLDER"] == "/runs/one/traj-test-1")
        #expect(machines.owners["traj-test-1"] == 4242)
    }

    @Test func judgesByTheAgentsExitWithoutACheck() async throws {
        let programs = FakeAgentPrograms()
        programs.setExit(AgentProgramExit(exitCode: 3), for: "traj-test-2")
        let batch = batch(programs)
        let result = await batch.run(try await plan(batch, request(count: 2)))
        #expect(result.clones[0].outcome.result == .passed)
        #expect(result.clones[0].outcome.score == 1)
        #expect(result.clones[0].outcome.judge == .agent)
        #expect(result.clones[1].outcome.result == .failed)
        #expect(result.clones[1].outcome.score == 0)
        #expect(result.clones[1].outcome.exitCode == 3)
        // A failed task is data: its entry is written and its clone deleted.
        #expect(result.clones[1].isCollected)
        #expect(result.collected == 2)
    }

    @Test func judgesByTheCheckWhenThereIsOne() async throws {
        let programs = FakeAgentPrograms()
        programs.setExit(AgentProgramExit(exitCode: 1), for: "traj-test-1")
        machines.setCheckExit(4, for: "traj-test-2")
        let batch = batch(programs)
        let script = Data("test -f /tmp/done\n".utf8)
        let result = await batch.run(try await plan(batch, request(count: 2), check: script))
        #expect(result.clones[0].outcome.result == .passed)
        #expect(result.clones[0].outcome.judge == .check)
        #expect(result.clones[1].outcome.result == .failed)
        #expect(result.clones[1].check?.exitCode == 4)
        #expect(machines.checks.map(\.script) == [script, script])
    }

    @Test func deletesACloneWhoseStartFailed() async throws {
        machines.failStart("traj-test-1")
        let batch = batch(FakeAgentPrograms())
        let result = await batch.run(try await plan(batch, request(count: 2)))
        let failed = result.clones[0]
        #expect(failed.outcome.result == .error)
        #expect(failed.outcome.score == nil)
        #expect(failed.failure != nil)
        #expect(failed.deleted)
        #expect(!failed.isCollected)
        #expect(failed.entries.isEmpty)
        #expect(result.clones[1].isCollected)
        #expect(machines.existing.isEmpty)
    }

    @Test func deletesACloneWhoseCloneCallFailed() async throws {
        machines.failClone("traj-test-1")
        let batch = batch(FakeAgentPrograms())
        let result = await batch.run(try await plan(batch, request(count: 1)))
        #expect(result.clones[0].outcome.result == .error)
        #expect(machines.deleted == ["traj-test-1"])
        #expect(machines.existing.isEmpty)
    }

    @Test func endsAnAgentAtItsTimeoutAndDeletesItsClone() async throws {
        let programs = FakeAgentPrograms(takes: .seconds(30))
        let batch = batch(programs)
        let result = await batch.run(try await plan(batch, request(count: 1, timeout: .milliseconds(20))))
        #expect(result.clones[0].agent?.timedOut == true)
        #expect(result.clones[0].outcome.result == .failed)
        #expect(result.clones[0].outcome.timedOut == true)
        #expect(machines.deleted == ["traj-test-1"])
    }

    @Test func aCancelEndsEveryAgentDeletesEveryCloneAndStartsNoMore() async throws {
        let programs = FakeAgentPrograms(takes: .seconds(30))
        let batch = batch(programs)
        let plan = try await plan(batch, request(count: 4, parallel: 2))
        let run = Task { await batch.run(plan) }
        try await eventually(every: .milliseconds(5)) { programs.runs.count >= 2 }
        run.cancel()
        let result = await run.value
        #expect(result.clones.map(\.outcome.result) == [.cancelled, .cancelled, .cancelled, .cancelled])
        #expect(Set(programs.cancelled) == ["traj-test-1", "traj-test-2"])
        #expect(Set(machines.deleted) == ["traj-test-1", "traj-test-2"])
        #expect(machines.existing.isEmpty)
        #expect(programs.runs.count == 2)
        #expect(entries.written.isEmpty)
    }

    // The start waits on a clock that never moves: only the cancel ends it.
    @Test func aCancelWhileAStartWaitsStillDeletesTheClone() async throws {
        machines.clock = ManualClock()
        machines.setStartDelay(.seconds(30))
        let batch = batch(FakeAgentPrograms())
        let plan = try await plan(batch, request(count: 1))
        let run = Task { await batch.run(plan) }
        try await eventually(every: .milliseconds(5)) { !machines.existing.isEmpty }
        run.cancel()
        let result = await run.value
        #expect(result.clones[0].outcome.result == .cancelled)
        #expect(result.clones[0].deleted)
        #expect(machines.deleted == ["traj-test-1"])
    }

    @Test func saysWhichCloneCouldNotBeDeleted() async throws {
        machines.failDelete("traj-test-1")
        let batch = batch(FakeAgentPrograms())
        let result = await batch.run(try await plan(batch, request(count: 1)))
        #expect(!result.clones[0].deleted)
        #expect(!result.clones[0].isCollected)
        #expect(result.clones[0].problems.contains { $0.contains("could not be deleted") })
    }

    // The error's own sentence ends at its period, which the rest of the problem does not repeat.
    @Test func saysWhyACloneCouldNotBeDeletedInWholeSentences() async throws {
        machines.failDelete("traj-test-1", with: .machineBeingReverted("traj-test-1"))
        let batch = batch(FakeAgentPrograms())
        let result = await batch.run(try await plan(batch, request(count: 1)))
        let problem = try #require(result.clones[0].problems.first)
        #expect(problem.hasPrefix("traj-test-1 could not be deleted: traj-test-1 is being reverted"), "\(problem)")
        #expect(problem.hasSuffix(". osmatesd deletes it once this run ends, as its owner."), "\(problem)")
        #expect(!problem.contains(".."), "\(problem)")
    }

    @Test func writesAnEntryForEachRecordedSessionTheFirstWithTheAgentsOutput() async throws {
        machines.setSessions(2)
        let batch = batch(FakeAgentPrograms())
        let result = await batch.run(try await plan(batch, request(count: 1)))
        #expect(result.clones[0].entries == ["traj-test-1", "traj-test-1-2"])
        let first = try #require(entries.written["/runs/one/traj-test-1"])
        #expect(first.draft.files == [TrajectoryPaths.agentOutput, TrajectoryPaths.agentErrors])
        #expect(first.draft.agent?.command == ["/usr/local/bin/agent", "--fast"])
        #expect(first.draft.task.machine == "ubuntu")
        #expect(first.draft.id == "open-files-traj-test-1")
        let second = try #require(entries.written["/runs/one/traj-test-1-2"])
        #expect(second.draft.files.isEmpty)
        #expect(second.draft.agent == nil)
    }

    @Test func aCloneWithoutARecordingGivesNoEntry() async throws {
        machines.setSessions(0)
        let batch = batch(FakeAgentPrograms())
        let result = await batch.run(try await plan(batch, request(count: 1)))
        #expect(result.clones[0].entries.isEmpty)
        #expect(!result.clones[0].isCollected)
        #expect(result.clones[0].problems.contains { $0.contains("no recording") })
    }

    @Test func needsTheEditionAndAValidRequest() async throws {
        let free = TrajectoryBatch(
            machines: machines, programs: FakeAgentPrograms(), entries: entries,
            editions: FakeEditionSource(.free(.account)), owner: 1)
        await #expect(throws: ServiceError.editionRequired(.trajectories, .free(.account))) {
            _ = try await free.plan(request(count: 1))
        }
        let batch = batch(FakeAgentPrograms())
        await #expect(throws: ServiceError.self) { _ = try await batch.plan(request(count: 0)) }
        await #expect(throws: ServiceError.self) { _ = try await batch.plan(request(count: 65)) }
        var noAgent = request(count: 1)
        noAgent.agent = []
        await #expect(throws: ServiceError.self) { _ = try await batch.plan(noAgent) }
        var badID = request(count: 1)
        badID.task.id = "../up"
        await #expect(throws: ServiceError.self) { _ = try await batch.plan(badID) }
        var elsewhere = request(count: 1)
        elsewhere.source = "fedora"
        await #expect(throws: ServiceError.noSuchMachine("fedora")) { _ = try await batch.plan(elsewhere) }
    }
}
