import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesPresentation
import OSMatesTesting
import Testing

// What a machine's Overview reads of the library: a refresh that fails says so, a compaction keeps its progress until
// its result is read, a worker's exit has its words, and Undo asks with the machine as it is now (ADR-0155).
extension LibraryModelTests {
    @Test func aFailedRefreshSaysTheDetailsMayBeOutOfDate() async throws {
        let dev = try await machine("dev")
        let model = makeModel()
        let running = try await run(model)
        model.selection = dev.id
        try await eventually(timeout: .seconds(3)) { model.selectedInfo?.status.id == dev.id }
        let entry = try #require(item(model, "dev"))
        #expect(!model.overviewFacts(of: entry).infoIsStale)

        service.interrupt(with: TestFailure())
        model.refreshInfo()

        try await eventually(timeout: .seconds(3)) { model.selectedInfoIsStale }
        #expect(model.selectedInfo?.status.id == dev.id, "what showed stays, said to be out of date")
        #expect(model.overviewFacts(of: entry).infoIsStale)
        service.restart(as: supervisor)
        model.refreshInfo()
        try await eventually(timeout: .seconds(3)) { !model.selectedInfoIsStale }
        running.cancel()
    }

    @Test func anotherSelectionForgetsTheFailedRefresh() async throws {
        let dev = try await machine("dev")
        let desk = try await machine("desk")
        let model = makeModel()
        let running = try await run(model)
        model.selection = dev.id
        try await eventually(timeout: .seconds(3)) { model.selectedInfo != nil }
        service.interrupt(with: TestFailure())
        model.refreshInfo()
        try await eventually(timeout: .seconds(3)) { model.selectedInfoIsStale }

        model.selection = desk.id

        #expect(!model.selectedInfoIsStale)
        service.restart(as: supervisor)
        running.cancel()
    }

    // The job's reads and the listing fail while the compaction fails: its progress stays until its result is read,
    // and the failure of one started here is told.
    @Test func aCompactionKeepsItsProgressUntilItsResultIsRead() async throws {
        _ = try await machine("dev")
        let reads = FailingJobReads(jobs)
        let model = makeModel(jobs: reads)
        let running = try await run(model)
        await store.holdCompactions()
        await model.compact(try #require(item(model, "dev")))
        try await eventually(timeout: .seconds(3)) { item(model, "dev")?.compaction?.fraction == 0.5 }
        let job = try #require(item(model, "dev")?.compaction?.job)

        await reads.fail(with: TestFailure())
        service.interrupt(with: TestFailure())
        try await eventually(timeout: .seconds(3)) { await reads.failed >= 2 }
        await #expect(throws: TestFailure.self) { try await model.reloadListing() }
        let refusal = ServiceError.insufficientSpace(
            needed: 51 << 30, available: 40 << 30, volume: "Macintosh HD", purpose: .compaction)
        await store.setCompactionFailure(refusal)
        await store.releaseCompactions()
        try await eventually(timeout: .seconds(3)) { try await jobs.job(job, waiting: .zero).state == .failed }

        #expect(item(model, "dev")?.compaction == LibraryEntry.Compaction(job: job, fraction: 0.5))
        #expect(item(model, "dev")?.canStart == false)
        service.restart(as: supervisor)
        try await model.reloadListing()
        #expect(item(model, "dev")?.compaction?.job == job, "the listing no longer names it, its result is not read")
        #expect(model.failure == nil)
        await reads.answer()
        try await eventually(timeout: .seconds(3)) { model.failure != nil }
        #expect(model.failure?.action == .compact && model.failure?.machine == "dev")
        #expect(String(describing: try #require(model.failure?.error)) == refusal.description)
        #expect(item(model, "dev")?.compaction == nil)
        running.cancel()
    }

    // A restarted osmatesd no longer knows the job, which ended with the one before: no result to tell.
    @Test func aCompactionOsmatesdNoLongerKnowsEnds() async throws {
        _ = try await machine("dev")
        let reads = FailingJobReads(jobs)
        let model = makeModel(jobs: reads)
        let running = try await run(model)
        await store.holdCompactions()
        await model.compact(try #require(item(model, "dev")))
        try await eventually(timeout: .seconds(3)) { item(model, "dev")?.compaction?.fraction == 0.5 }
        let job = try #require(item(model, "dev")?.compaction?.job)

        await reads.fail(with: ServiceError.noSuchJob(job.description))

        try await eventually(timeout: .seconds(3)) { item(model, "dev")?.compaction == nil }
        #expect(await reads.failed == 1, "a job osmatesd no longer knows is not asked for again")
        #expect(model.failure == nil)
        await store.releaseCompactions()
        running.cancel()
    }

    // A worker that exits says how in the machine's status, without an explanation: the Overview shows those words.
    @Test func theOverviewSaysHowAWorkerExited() async throws {
        let dev = try await machine("dev")
        let model = makeModel()
        try await runMachine(dev)
        #expect(await model.load())

        launcher.exit(7)

        let detail = "The worker exited without reporting a final state."
        try await eventually(timeout: .seconds(3)) {
            try await model.reloadListing()
            return item(model, "dev")?.state == .failed(detail)
        }
        let facts = model.overviewFacts(of: try #require(item(model, "dev")))
        #expect(facts.failure == nil && facts.failureDetail == detail)
    }

    // A stopped machine starts and gets a newer session snapshot while the first question is open: the second reads it
    // running (ADR-0077 point 10).
    @Test func undoAsksAgainWithTheMachineAsItIsNow() async throws {
        let desk = try await machine("desk")
        let first = try await sessionSnapshot(of: desk, by: "codex")
        let model = makeModel()
        let running = try await run(model)
        defer { running.cancel() }
        let entry = try #require(item(model, "desk"))
        var asked: [MachineInfo?] = []

        await model.undoAgentSession(of: entry, to: first, info: await model.info(of: entry)) { _, info in
            asked.append(info)
            guard asked.count == 1 else { return false }
            try? await runMachine(desk)
            _ = try? await sessionSnapshot(of: desk, by: "claude-code")
            return true
        }

        #expect(asked.map { $0?.status.state } == [.stopped, .running])
        #expect(model.failure == nil)
    }

    // VS Code's Include is ssh by name's: the Overview reads both from the model.
    @Test func theOverviewSaysHowSSHReachesTheMachine() async throws {
        _ = try await runSSHMachine()
        let model = makeModel()
        let running = try await run(model)
        try await eventually(timeout: .seconds(3)) { item(model, "dev")?.state == .running }
        let dev = try #require(item(model, "dev"))

        let facts = model.overviewFacts(of: dev)

        #expect(!facts.ssh.byName && facts.ssh.hostName == "dev" && facts.ssh.command == model.sshCommand(of: dev))
        #expect(facts.actions.allows(.openTerminal) && !facts.ssh.isOpening)
        ssh.addByHand()
        await model.refreshSSH()
        #expect(model.overviewFacts(of: dev).ssh.byName && model.overviewFacts(of: dev).ssh.command == "ssh dev")
        running.cancel()
    }
}
