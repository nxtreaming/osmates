import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesApplication

// A snapshot's hold lasts as long as APFS takes to give the copies their own data: the guest's clock is set after it,
// silence during it is no lost agent, and a long one says so (ADR-0053).
extension VirtualMachineRunnerTests {
    static let snapshotFolder = URL(filePath: "/tmp/snapshot")
    static let takingSnapshot = FakeWorkerCoordinator.Report(state: .running, detail: "Taking a snapshot.")

    func agentAnswers(_ runner: VirtualMachineRunner) async throws {
        try await eventually { await runner.agentStatus().guest != nil }
    }

    @Test func setsTheGuestClockAfterASnapshot() async throws {
        let (runner, machine, run, _) = try await runningMachine()
        try await agentAnswers(runner)
        #expect(machine.guest.clockSettings.count == 1, "the agent's first answer")

        let taken = Date.now
        #expect(try await runner.snapshot(into: Self.snapshotFolder, includingMemory: false).isWhole)

        try await eventually { machine.guest.clockSettings.count == 2 }
        #expect(try #require(machine.guest.clockSettings.last).date >= taken)
        machine.finish(with: .stopped)
        await run.value
    }

    // A clock step that began before the hold and ends after it set the time from before the hold.
    @Test func setsTheClockAgainWhenASnapshotComesDuringAClockStep() async throws {
        let (runner, machine, run, coordinator) = try await runningMachine()
        try await agentAnswers(runner)
        machine.guest.holdsClockSettings = true
        machine.emit(.paused(Self.volumeFull))
        machine.emit(.resumed)
        try await eventually { coordinator.reportedStates == [.running, .paused, .running] }

        _ = try await runner.snapshot(into: Self.snapshotFolder, includingMemory: false).isWhole
        let snapshotted = Date.now
        machine.guest.holdsClockSettings = false

        try await eventually { machine.guest.clockSettings.count == 3 }
        #expect(try #require(machine.guest.clockSettings.last).date >= snapshotted)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func leavesTheClockOfAPausedMachinesSnapshotToItsResume() async throws {
        let (runner, machine, run, _) = try await runningMachine()
        try await agentAnswers(runner)
        try await runner.pause()

        _ = try await runner.snapshot(into: Self.snapshotFolder, includingMemory: false).isWhole
        try await Task.sleep(for: .milliseconds(100))
        #expect(machine.guest.clockSettings.count == 1, "the agent's first answer")

        try await runner.resume()
        try await eventually { machine.guest.clockSettings.count == 2 }
        machine.finish(with: .stopped)
        await run.value
    }

    // Past its bound the snapshot goes on, its disks as after a power cut; a suspend's longer bound is not its own
    // (ADR-0064 point 22).
    @Test(arguments: [false, true])
    func takesTheSnapshotOnceTheAgentsFlushOutlastsItsBound(includingMemory: Bool) async throws {
        let (runner, machine, run, _) = try await runningMachine(
            suspendFlush: .seconds(30), snapshotFlush: .milliseconds(300))
        try await agentAnswers(runner)
        machine.guest.holdsDiskFlushes = true

        let started = ContinuousClock.now
        let isWhole = try await runner.snapshot(into: Self.snapshotFolder, includingMemory: includingMemory).isWhole
        let took = ContinuousClock.now - started

        #expect(isWhole == includingMemory, "crash-consistent disks, whole with the memory")
        #expect(took >= .milliseconds(300) && took < .seconds(10), "\(took)")
        #expect(machine.snapshots.map(\.includingMemory) == [includingMemory] && machine.guest.diskFlushes == 0)
        machine.guest.holdsDiskFlushes = false
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func countsTheDisksFlushedWithinTheBound() async throws {
        let (runner, machine, run, _) = try await runningMachine(snapshotFlush: .seconds(5))
        try await agentAnswers(runner)

        #expect(try await runner.snapshot(into: Self.snapshotFolder, includingMemory: false).isWhole)

        #expect(machine.guest.diskFlushes == 1)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func reportsNoLostAgentDuringALongSnapshot() async throws {
        let (runner, machine, run, coordinator) = try await runningMachine()
        try await agentAnswers(runner)
        machine.holdSnapshots()
        let snapshot = Task { try await runner.snapshot(into: Self.snapshotFolder, includingMemory: false).isWhole }
        try await eventually { machine.snapshots.count == 1 }

        // Held far past the 100 milliseconds after which a silent agent is lost.
        machine.guest.disconnect()
        machine.refuseGuestAgentConnections(.max)
        try await Task.sleep(for: .milliseconds(600))
        #expect(!coordinator.events.contains(.agentLost))
        #expect(!coordinator.events.contains(.guestUnresponsive))

        machine.refuseGuestAgentConnections(0)
        machine.releaseSnapshots()
        _ = try await snapshot.value
        try await agentAnswers(runner)
        #expect(!coordinator.events.contains(.agentLost))
        machine.finish(with: .stopped)
        await run.value
    }

    var shownSpec: VirtualMachineSpec {
        var spec = spec
        spec.display = DisplaySpec(width: 800, height: 600)
        return spec
    }

    // From the hold's start, not from its report a second later (ADR-0009).
    @Test func theDockTileTakesNoScreenWhileASnapshotHoldsTheGuest() async throws {
        let (runner, machine, run, coordinator) = try await runningMachine(shownSpec)
        try await agentAnswers(runner)
        #expect(try await runner.tileScreenshot(maxPixelSize: 256) != nil)
        machine.holdSnapshots()
        let snapshot = Task { try await runner.snapshot(into: Self.snapshotFolder, includingMemory: false).isWhole }
        try await eventually { machine.snapshots.count == 1 }

        #expect(try await runner.tileScreenshot(maxPixelSize: 256) == nil)
        #expect(machine.screenshotSizes == [256])
        #expect(!coordinator.reports.contains(Self.takingSnapshot))

        machine.releaseSnapshots()
        _ = try await snapshot.value
        #expect(try await runner.tileScreenshot(maxPixelSize: 256) != nil)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func theDockTileTakesNoScreenWhilePaused() async throws {
        let (runner, machine, run, _) = try await runningMachine(shownSpec)
        try await runner.pause()

        #expect(try await runner.tileScreenshot(maxPixelSize: 256) == nil)
        #expect(machine.screenshotSizes.isEmpty)

        try await runner.resume()
        #expect(try await runner.tileScreenshot(maxPixelSize: 256) != nil)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func reportsTakingASnapshotAfterASecond() async throws {
        let (runner, machine, run, coordinator) = try await runningMachine(snapshotShownAfter: .milliseconds(100))
        try await agentAnswers(runner)
        let reports = await runner.reports()
        var window = reports.makeAsyncIterator()
        machine.holdSnapshots()
        let snapshot = Task { try await runner.snapshot(into: Self.snapshotFolder, includingMemory: false).isWhole }

        try await eventually { coordinator.reports.last == Self.takingSnapshot }
        var shown = await window.next()
        while shown?.isTakingSnapshot != true {
            shown = await window.next()
        }
        #expect(shown?.state == .running && shown?.detail == "Taking a snapshot.")

        machine.releaseSnapshots()
        _ = try await snapshot.value
        try await eventually { coordinator.reports.last == .init(state: .running) }
        while shown?.isTakingSnapshot != false {
            shown = await window.next()
        }
        #expect(shown?.detail == nil)
        machine.finish(with: .stopped)
        await run.value
    }

    // The guest's grace has started, and a hold would take from it.
    @Test func refusesASnapshotOnceTheShutdownStarted() async throws {
        let (runner, machine, run, _) = try await runningMachine()
        try await agentAnswers(runner)
        machine.guest.powerOffOutcome = .ignored
        let shutDown = Task { await runner.shutDown(timeout: .milliseconds(500)) }
        try await eventually { machine.guest.powerOffs == 1 }

        await #expect(throws: ServiceError.workerNotReady(spec.name)) {
            try await runner.snapshot(into: Self.snapshotFolder, includingMemory: false).isWhole
        }
        #expect(machine.snapshots.isEmpty)
        await shutDown.value
        await run.value
    }

    @Test func saysNothingForAShortSnapshot() async throws {
        let (runner, machine, run, coordinator) = try await runningMachine(snapshotShownAfter: .milliseconds(300))
        try await agentAnswers(runner)

        _ = try await runner.snapshot(into: Self.snapshotFolder, includingMemory: false).isWhole
        try await Task.sleep(for: .milliseconds(400))

        #expect(!coordinator.reports.contains(Self.takingSnapshot))
        #expect(coordinator.reports == [.init(state: .running)])
        machine.finish(with: .stopped)
        await run.value
    }

    // ADR-0064: a save of memory needs the machine's memory and 1 GiB more of the space for important use first.
    @Test func refusesAMemorySnapshotWithoutRoom() async throws {
        let needed = SavedStateFiles.spaceNeeded(forMemory: spec.memorySize)
        let asked = Mutex<[URL]>([])
        let (runner, machine, run, _) = try await runningMachine(capacity: { folder in
            asked.withLock { $0.append(folder) }
            return LibraryVolume(name: "Macintosh HD", available: needed - 1, free: needed - 1)
        })
        await #expect(
            throws: ServiceError.insufficientSpace(
                needed: needed, available: needed - 1, volume: "Macintosh HD", purpose: .memory)
        ) {
            _ = try await runner.snapshot(into: Self.snapshotFolder, includingMemory: true).isWhole
        }
        #expect(machine.snapshots.isEmpty)
        #expect(asked.withLock { $0 } == [Self.snapshotFolder])
        _ = try await runner.snapshot(into: Self.snapshotFolder, includingMemory: false).isWhole
        #expect(machine.snapshots.map(\.includingMemory) == [false], "the disks need no room")
        #expect(asked.withLock { $0 } == [Self.snapshotFolder])
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func takesAMemorySnapshotWithRoom() async throws {
        let needed = SavedStateFiles.spaceNeeded(forMemory: spec.memorySize)
        let (runner, machine, run, _) = try await runningMachine(capacity: { _ in
            LibraryVolume(name: "Macintosh HD", available: needed, free: needed)
        })
        #expect(try await runner.snapshot(into: Self.snapshotFolder, includingMemory: true).isWhole)
        #expect(machine.snapshots.map(\.includingMemory) == [true])
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func takesAMemorySnapshotWhenItsRoomCannotBeRead() async throws {
        struct Unreadable: Error {}
        let (runner, machine, run, _) = try await runningMachine(capacity: { _ in throw Unreadable() })
        #expect(try await runner.snapshot(into: Self.snapshotFolder, includingMemory: true).isWhole)
        #expect(machine.snapshots.map(\.includingMemory) == [true])
        machine.finish(with: .stopped)
        await run.value
    }
}
