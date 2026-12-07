import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// The discs in a running machine's drives, through the runner (ADR-0152).
extension VirtualMachineRunnerTests {
    static let firstDisc = URL(filePath: "/Users/me/osmdisc1.iso")
    static let secondDisc = URL(filePath: "/Users/me/osmdisc2.iso")

    func discMachine(
        drives: [DiscDrive] = [DiscDrive()], images: FakeDiscImages = FakeDiscImages(),
        guest: FakeDiscGuest = .letsGo, takes: Bool = true, ownDiscs: [URL] = [], copiedDisc: URL? = nil,
        timing: VirtualMachineRunner.Timing = VirtualMachineRunner.Timing(
            heartbeatInterval: .milliseconds(20), discOpen: .milliseconds(300), discGuestWait: .milliseconds(300))
    ) async throws -> (VirtualMachineRunner, FakeMachine, Task<Void, Never>, FakeWorkerCoordinator) {
        var spec = spec
        spec.boot = .firmware(
            FirmwareBoot(
                code: URL(filePath: "/firmware/code.fd"), variables: URL(filePath: "/machine/nvram.bin"),
                processor: .standard))
        spec.guestSystem = .windows
        spec.discDrives = drives
        let assignment = MachineAssignment(
            spec: spec, lock: URL(filePath: "/fake/Machines/x.osmate/worker.lock"),
            protectedFolders: Self.protected, ownDiscs: ownDiscs, copiedDisc: copiedDisc,
            discClones: URL(filePath: "/fake/Machines/x.osmate/discs", directoryHint: .isDirectory))
        let coordinator = FakeWorkerCoordinator(assignment: assignment)
        engine.discGuest = guest
        engine.takesDiscs = takes
        let runner = VirtualMachineRunner(
            id: spec.id, worker: 77, coordinator: coordinator, engine: engine, hostNetwork: FakeHostNetwork(),
            retryDelays: [.milliseconds(1)], timing: timing, guestAgents: .success(FakeGuestAgent.packages),
            discImages: images)
        let made = engine.machines.count
        let run = Task { await runner.run(assignment) }
        try await eventually { coordinator.reportedStates.last == .running }
        let machine = try #require(engine.machines.dropFirst(made).first)
        return (runner, machine, run, coordinator)
    }

    // What the window's report says now.
    func latestReport(of runner: VirtualMachineRunner) async -> MachineReport? {
        var reports = await runner.reports().makeAsyncIterator()
        return await reports.next()
    }

    @Test(.timeLimit(.minutes(1))) func opensTheStartsDiscsAndLeavesOutOneThatDoesNotOpen() async throws {
        let images = FakeDiscImages()
        images.refuse(Self.secondDisc, .link)
        let (runner, machine, run, coordinator) = try await discMachine(
            drives: [DiscDrive(disc: Self.firstDisc), DiscDrive(disc: Self.secondDisc)], images: images)

        #expect(machine.startDiscs.discs.map { $0?.path } == [Self.firstDisc, nil])
        #expect(
            machine.startDiscs.clones == URL(filePath: "/fake/Machines/x.osmate/discs", directoryHint: .isDirectory))
        #expect(images.opened.map(\.protected) == [Self.protected, Self.protected])
        #expect(
            coordinator.events.contains(
                .discUnavailable(drive: 2, name: "osmdisc2.iso", reason: DiscRefusal.link.description)))
        #expect(await runner.assignment?.spec.discDrives == [DiscDrive(disc: Self.firstDisc), DiscDrive()])
        machine.finish(with: .stopped)
        await run.value
    }

    // The person's disc that opened before it closes with the failed start.
    @Test(.timeLimit(.minutes(1))) func aRequiredDiscThatDoesNotOpenFailsTheStart() async throws {
        let images = FakeDiscImages()
        images.refuse(Self.secondDisc, .missing)
        var spec = spec
        spec.boot = .firmware(
            FirmwareBoot(
                code: URL(filePath: "/firmware/code.fd"), variables: URL(filePath: "/machine/nvram.bin"),
                processor: .standard))
        spec.discDrives = [DiscDrive(disc: Self.firstDisc), DiscDrive(disc: Self.secondDisc, isRequired: true)]
        let assignment = MachineAssignment(spec: spec)
        let coordinator = FakeWorkerCoordinator(assignment: assignment)
        let runner = VirtualMachineRunner(
            id: spec.id, worker: 77, coordinator: coordinator, engine: engine, hostNetwork: FakeHostNetwork(),
            retryDelays: [.milliseconds(1)], guestAgents: .success(FakeGuestAgent.packages), discImages: images)
        let made = engine.machines.count
        await runner.run(assignment)
        #expect(coordinator.reportedStates.last == .failed)
        #expect(engine.machines.count == made, "no machine was made")
        #expect(images.opened.count == 2 && images.openDiscs == 0)
        #expect(await runner.assignment?.spec.discDrives == spec.discDrives)
    }

    // A machine whose disk has no boot loader has nothing else to boot: the disc fails the start, which osmatesd words
    // with the disc, and its record stays for the next one (ADR-0204).
    @Test(.timeLimit(.minutes(1))) func aDiscTheStartNeedsThatDoesNotOpenFailsTheStart() async throws {
        let images = FakeDiscImages()
        images.refuse(Self.firstDisc, .missing)
        var spec = spec
        spec.discDrives = [DiscDrive(disc: Self.firstDisc)]
        let assignment = MachineAssignment(spec: spec, startsFromDisc: true)
        let coordinator = FakeWorkerCoordinator(assignment: assignment)
        let runner = VirtualMachineRunner(
            id: spec.id, worker: 77, coordinator: coordinator, engine: engine, hostNetwork: FakeHostNetwork(),
            retryDelays: [.milliseconds(1)], guestAgents: .success(FakeGuestAgent.packages), discImages: images)
        let made = engine.machines.count
        await runner.run(assignment)
        #expect(coordinator.reportedStates.last == .failed)
        let failure = StartFailure.nothingToStartFrom(disc: "osmdisc1.iso", reason: .missing)
        #expect(coordinator.workerReports.last?.startFailure == failure)
        #expect(coordinator.reports.last?.detail == failure.description)
        #expect(engine.machines.count == made, "no machine was made")
        #expect(await runner.assignment?.spec.discDrives == spec.discDrives)
        #expect(!coordinator.events.contains { if case .discUnavailable = $0 { true } else { false } })
    }

    // A window kept after the stop keeps its runner: the run's discs close, and the drives keep their paths.
    @Test(.timeLimit(.minutes(1))) func aStoppedRunLetsItsDiscsGo() async throws {
        let images = FakeDiscImages()
        let drives = [DiscDrive(disc: Self.firstDisc), DiscDrive(disc: Self.secondDisc)]
        let runner: VirtualMachineRunner
        do {
            let (running, machine, run, _) = try await discMachine(drives: drives, images: images)
            runner = running
            #expect(images.openDiscs == 2)
            machine.finish(with: .stopped)
            await run.value
        }
        await runner.releaseMachine()

        #expect(images.openDiscs == 0)
        #expect(await runner.assignment?.spec.discDrives == drives)
    }

    @Test(.timeLimit(.minutes(1))) func insertsWhileRunning() async throws {
        let (runner, machine, run, coordinator) = try await discMachine()

        try await runner.apply(.disc(.insert(Self.firstDisc, drive: 1, force: false)))

        #expect(machine.discChanges == ["insert osmdisc1.iso in 1"])
        #expect(await runner.assignment?.spec.discDrives == [DiscDrive(disc: Self.firstDisc)])
        #expect(coordinator.events.contains(.discInserted(drive: 1, name: "osmdisc1.iso")))
        let report = try #require(await latestReport(of: runner))
        #expect(report.discDrives == [DiscDrive(disc: Self.firstDisc)] && report.takesDiscs && !report.isChangingDisc)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test(.timeLimit(.minutes(1))) func refusesWhilePaused() async throws {
        let (runner, machine, run, _) = try await discMachine()
        try await runner.pause()
        try await eventually { await self.latestReport(of: runner)?.state == .paused }

        await #expect(throws: ServiceError.discNotNow(machine: spec.name, .paused)) {
            try await runner.apply(.disc(.insert(Self.firstDisc, drive: 1, force: false)))
        }
        #expect(machine.discChanges.isEmpty)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test(.timeLimit(.minutes(1))) func refusesALiveInsertARunWithoutAControllerCannotTake() async throws {
        let (runner, machine, run, _) = try await discMachine(takes: false)

        await #expect(throws: ServiceError.discNotNow(machine: spec.name, .atStart)) {
            try await runner.apply(.disc(.insert(Self.firstDisc, drive: 1, force: false)))
        }
        #expect(await latestReport(of: runner)?.takesDiscs == false)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test(.timeLimit(.minutes(1))) func ejectsAnUnheldDiscAtOnce() async throws {
        let (runner, machine, run, coordinator) = try await discMachine(drives: [DiscDrive(disc: Self.firstDisc)])

        try await runner.apply(.disc(.eject(drive: 1, force: false)))

        #expect(machine.discChanges == ["eject 1"])
        #expect(coordinator.events.contains(.discEjected(drive: 1, name: "osmdisc1.iso", by: .person)))
        #expect(await runner.assignment?.spec.discDrives == [DiscDrive()])
        machine.finish(with: .stopped)
        await run.value
    }

    @Test(.timeLimit(.minutes(1))) func waitsForTheGuestThenSaysItKeptTheDisc() async throws {
        let (runner, machine, run, _) = try await discMachine(
            drives: [DiscDrive(disc: Self.firstDisc)], guest: .keeps)

        let asked = ContinuousClock.now
        await #expect(
            throws: ServiceError.discHeldByGuest(
                machine: spec.name, disc: "osmdisc1.iso", system: .windows, change: .eject(drive: 1, force: false))
        ) {
            try await runner.apply(.disc(.eject(drive: 1, force: false)))
        }
        #expect(ContinuousClock.now - asked >= .milliseconds(300), "the guest's wait")
        #expect(machine.discChanges == ["ask 1"])
        #expect(await runner.assignment?.spec.discDrives == [DiscDrive(disc: Self.firstDisc)], "the disc stays")
        machine.finish(with: .stopped)
        await run.value
    }

    @Test(.timeLimit(.minutes(1))) func answersOnceTheGuestEjects() async throws {
        let (runner, machine, run, coordinator) = try await discMachine(
            drives: [DiscDrive(disc: Self.firstDisc)], guest: .ejectsOnRequest,
            timing: VirtualMachineRunner.Timing(heartbeatInterval: .milliseconds(20), discGuestWait: .seconds(10)))

        let asked = ContinuousClock.now
        try await runner.apply(.disc(.eject(drive: 1, force: false)))

        #expect(ContinuousClock.now - asked < .seconds(5), "it answered with the guest, not after the wait")
        #expect(machine.discChanges == ["ask 1", "guest ejects 1"])
        #expect(coordinator.events.contains(.discEjected(drive: 1, name: "osmdisc1.iso", by: .person)))
        #expect(!coordinator.events.contains(.discEjected(drive: 1, name: "osmdisc1.iso", by: .guest)))
        machine.finish(with: .stopped)
        await run.value
    }

    @Test(.timeLimit(.minutes(1))) func forceEjectsAHeldDisc() async throws {
        let (runner, machine, run, coordinator) = try await discMachine(
            drives: [DiscDrive(disc: Self.firstDisc)], guest: .keeps)

        try await runner.apply(.disc(.eject(drive: 1, force: true)))

        #expect(machine.discChanges == ["eject 1, forced"])
        #expect(coordinator.events.contains(.discEjected(drive: 1, name: "osmdisc1.iso", by: .forced)))
        machine.finish(with: .stopped)
        await run.value
    }

    @Test(.timeLimit(.minutes(1))) func aChangeOpensTheNewImageBeforeTheEject() async throws {
        let images = FakeDiscImages()
        let (runner, machine, run, coordinator) = try await discMachine(
            drives: [DiscDrive(disc: Self.firstDisc)], images: images)

        try await runner.apply(.disc(.insert(Self.secondDisc, drive: 1, force: false)))

        #expect(images.opened.map(\.disc) == [Self.firstDisc, Self.secondDisc])
        #expect(machine.discChanges == ["eject 1", "insert osmdisc2.iso in 1"])
        #expect(coordinator.events.contains(.discInserted(drive: 1, name: "osmdisc2.iso")))
        machine.finish(with: .stopped)
        await run.value
    }

    @Test(.timeLimit(.minutes(1))) func aRefusedImageLeavesTheOldDisc() async throws {
        let images = FakeDiscImages()
        images.refuse(Self.secondDisc, .notRegular)
        let (runner, machine, run, _) = try await discMachine(
            drives: [DiscDrive(disc: Self.firstDisc)], images: images)

        await #expect(throws: ServiceError.discUnavailable(disc: "osmdisc2.iso", reason: .notRegular)) {
            try await runner.apply(.disc(.insert(Self.secondDisc, drive: 1, force: false)))
        }
        #expect(machine.discChanges.isEmpty)
        #expect(await runner.assignment?.spec.discDrives == [DiscDrive(disc: Self.firstDisc)])
        machine.finish(with: .stopped)
        await run.value
    }

    @Test(.timeLimit(.minutes(1))) func anOpenPastItsLimitIsClosedLater() async throws {
        let images = FakeDiscImages()
        let (runner, machine, run, _) = try await discMachine(images: images)
        await images.withOpensHeld {
            await #expect(
                throws: ServiceError.discUnavailable(disc: "osmdisc1.iso", reason: .askingPermission(folder: "me"))
            ) {
                try await runner.apply(.disc(.insert(Self.firstDisc, drive: 1, force: false)))
            }
            #expect(images.heldOpens == 1, "the open still waits")
        }
        try await eventually { images.heldOpens == 0 }
        #expect(machine.discChanges.isEmpty, "the late open reaches no drive")
        machine.finish(with: .stopped)
        await run.value
    }

    @Test(.timeLimit(.minutes(1))) func aGuestEjectBeforeTheInsertReturnsLeavesTheDriveEmpty() async throws {
        let (runner, machine, run, coordinator) = try await discMachine(guest: .ejectsAsItGoesIn)

        try await runner.apply(.disc(.insert(Self.firstDisc, drive: 1, force: false)))

        #expect(machine.discChanges == ["insert osmdisc1.iso in 1", "guest ejects 1"])
        #expect(coordinator.events.contains(.discInserted(drive: 1, name: "osmdisc1.iso")))
        #expect(coordinator.events.count { $0 == .discEjected(drive: 1, name: "osmdisc1.iso", by: .guest) } == 1)
        #expect(await runner.assignment?.spec.discDrives == [DiscDrive()])
        #expect(try #require(await latestReport(of: runner)).discDrives == [DiscDrive()])
        machine.finish(with: .stopped)
        await run.value
    }

    @Test(.timeLimit(.minutes(1))) func anInsertThatOutlivesItsRunKeepsOnlyThePath() async throws {
        let (runner, machine, run, _) = try await discMachine()
        machine.stopsAsADiscGoesIn = true

        try await runner.apply(.disc(.insert(Self.firstDisc, drive: 1, force: false)))
        await run.value

        #expect(await runner.runEnded)
        #expect(await runner.discs.loaded.isEmpty)
        #expect(await runner.assignment?.spec.discDrives == [DiscDrive(disc: Self.firstDisc)])
    }

    @Test(.timeLimit(.minutes(1))) func aGuestEjectWithNoChangeIsRecordedOnce() async throws {
        let (runner, machine, run, coordinator) = try await discMachine(drives: [DiscDrive(disc: Self.firstDisc)])

        machine.guestEjects(0)
        try await eventually {
            coordinator.events.contains(.discEjected(drive: 1, name: "osmdisc1.iso", by: .guest))
        }
        machine.guestEjects(0)
        try await Task.sleep(for: .milliseconds(100))
        #expect(coordinator.events.count { $0 == .discEjected(drive: 1, name: "osmdisc1.iso", by: .guest) } == 1)
        #expect(await runner.assignment?.spec.discDrives == [DiscDrive()])
        machine.finish(with: .stopped)
        await run.value
    }

    @Test(.timeLimit(.minutes(1))) func refusesARequiredDriveAndOneTheMachineLacks() async throws {
        let (runner, machine, run, _) = try await discMachine(
            drives: [DiscDrive(), DiscDrive(disc: Self.secondDisc, isRequired: true)])

        await #expect(throws: ServiceError.noDiscDrive(machine: spec.name, drive: 2, required: true)) {
            try await runner.apply(.disc(.eject(drive: 2, force: true)))
        }
        await #expect(throws: ServiceError.noDiscDrive(machine: spec.name, drive: 3, required: false)) {
            try await runner.apply(.disc(.eject(drive: 3, force: false)))
        }
        machine.finish(with: .stopped)
        await run.value
    }

    // An installation's discs and the guest tools are OSMates' own, inside the library; the person's never are.
    @Test(.timeLimit(.minutes(1))) func opensOnlyOSMatesOwnRequiredDiscsInsideTheLibrary() async throws {
        let tools = URL(filePath: "/fake/Machines/x.osmate/agent.iso")
        let images = FakeDiscImages()
        let (_, machine, run, _) = try await discMachine(
            drives: [DiscDrive(disc: Self.firstDisc), DiscDrive(disc: tools, isRequired: true)], images: images,
            ownDiscs: [tools])

        #expect(images.opened.map(\.disc) == [Self.firstDisc, tools])
        #expect(images.opened.map(\.protected) == [Self.protected, []])
        machine.finish(with: .stopped)
        await run.value
    }

    @Test(.timeLimit(.minutes(1))) func aDiscNamedOwnInAPersonsDriveIsKeptOut() async throws {
        let inside = URL(filePath: "/fake/Machines/x.osmate/agent.iso")
        let images = FakeDiscImages()
        let (_, machine, run, _) = try await discMachine(
            drives: [DiscDrive(disc: inside)], images: images, ownDiscs: [inside])
        #expect(images.opened.map(\.protected) == [Self.protected])
        machine.finish(with: .stopped)
        await run.value
    }

    // Linux from an ISO's copy of an ISO from another volume is in the machine's bundle, and only drive 1 opens it there
    // (ADR-0204).
    @Test(.timeLimit(.minutes(1))) func opensTheMachinesCopyOfAnISOInDriveOne() async throws {
        let copy = URL(filePath: "/fake/Machines/x.osmate/copied-disc/ubuntu.iso")
        let images = FakeDiscImages()
        let (_, machine, run, _) = try await discMachine(
            drives: [DiscDrive(disc: copy), DiscDrive(disc: copy)], images: images, copiedDisc: copy)
        #expect(images.opened.map(\.disc) == [copy, copy])
        #expect(images.opened.map(\.protected) == [[], Self.protected])
        machine.finish(with: .stopped)
        await run.value
    }

    // Virtualization.framework's clone of a disc on another volume fails before the old disc leaves.
    @Test(.timeLimit(.minutes(1))) func aDiscTheMachineCannotTakeLeavesTheOldDisc() async throws {
        let (runner, machine, run, _) = try await discMachine(drives: [DiscDrive(disc: Self.firstDisc)])
        let refusal = ServiceError.discUnavailable(disc: "osmdisc2.iso", reason: .otherVolume)
        machine.discPreparationFailure = refusal

        await #expect(throws: refusal) {
            try await runner.apply(.disc(.insert(Self.secondDisc, drive: 1, force: false)))
        }
        #expect(machine.discChanges.isEmpty, "the old disc stayed in")
        #expect(await runner.assignment?.spec.discDrives == [DiscDrive(disc: Self.firstDisc)])
        machine.finish(with: .stopped)
        await run.value
    }

    @Test(.timeLimit(.minutes(1))) func aChangeThatFailsAfterThePreparationUndoesIt() async throws {
        let (runner, machine, run, _) = try await discMachine(drives: [DiscDrive(disc: Self.firstDisc)], guest: .keeps)

        await #expect(throws: ServiceError.self) {
            try await runner.apply(.disc(.insert(Self.secondDisc, drive: 1, force: false)))
        }
        #expect(machine.preparedDiscs.map(\.isDiscarded) == [true])
        #expect(machine.discChanges == ["ask 1"])
        machine.finish(with: .stopped)
        await run.value
    }

    // A pause that comes while the image opens is met once it opened: the drive does not change in a paused machine.
    @Test(.timeLimit(.minutes(1))) func checksTheMachineAgainOnceTheImageOpened() async throws {
        let images = FakeDiscImages()
        let (runner, machine, run, _) = try await discMachine(
            images: images,
            timing: VirtualMachineRunner.Timing(heartbeatInterval: .milliseconds(20), discOpen: .seconds(10)))
        let insert = try await images.withOpensHeld {
            let insert = Task { try await runner.apply(.disc(.insert(Self.firstDisc, drive: 1, force: false))) }
            try await eventually { images.heldOpens == 1 }
            try await runner.pause()
            return insert
        }

        await #expect(throws: ServiceError.discNotNow(machine: spec.name, .paused)) { try await insert.value }
        #expect(machine.discChanges.isEmpty)
        #expect(machine.preparedDiscs.isEmpty)
        machine.finish(with: .stopped)
        await run.value
    }

    // A snapshot that comes while the guest is asked for the disc waits for the change, and saves the drive as it left.
    @Test(.timeLimit(.minutes(1))) func aSnapshotWaitsForTheDiscChange() async throws {
        let (runner, machine, run, _) = try await discMachine(
            drives: [DiscDrive(disc: Self.firstDisc)], guest: .ejectsOnRequest,
            timing: VirtualMachineRunner.Timing(heartbeatInterval: .milliseconds(20), discGuestWait: .seconds(10)))
        machine.guestEjectDelay = .milliseconds(300)
        let eject = Task { try await runner.apply(.disc(.eject(drive: 1, force: false))) }
        try await eventually { machine.discChanges == ["ask 1"] }

        let taken = try await runner.snapshot(into: Self.snapshotFolder, includingMemory: true)
        #expect(taken.disc == nil, "saved after the guest let the disc go")
        try await eject.value
        #expect(machine.discChanges == ["ask 1", "guest ejects 1"])
        machine.finish(with: .stopped)
        await run.value
    }

    @Test(.timeLimit(.minutes(1))) func aSnapshotWithMemoryNamesTheDisc() async throws {
        let (runner, machine, run, _) = try await discMachine(drives: [DiscDrive(disc: Self.firstDisc)])
        #expect(try await runner.snapshot(into: Self.snapshotFolder, includingMemory: true).disc == Self.firstDisc)
        #expect(try await runner.snapshot(into: Self.snapshotFolder, includingMemory: false).disc == nil)
        machine.finish(with: .stopped)
        await run.value
    }

    // The guest's answer comes before the request returns: it answers the eject, and is not its own.
    @Test(.timeLimit(.minutes(1))) func takesAnAnswerThatCameBeforeTheRequestReturned() async throws {
        let (runner, machine, run, coordinator) = try await discMachine(
            drives: [DiscDrive(disc: Self.firstDisc)], guest: .ejectsAtOnce)

        try await runner.apply(.disc(.eject(drive: 1, force: false)))

        #expect(machine.discChanges == ["ask 1", "guest ejects 1"])
        #expect(coordinator.events.contains(.discEjected(drive: 1, name: "osmdisc1.iso", by: .person)))
        #expect(!coordinator.events.contains(.discEjected(drive: 1, name: "osmdisc1.iso", by: .guest)))
        #expect(await runner.assignment?.spec.discDrives == [DiscDrive()])
        machine.finish(with: .stopped)
        await run.value
    }

    // The first eject's wait would have ended at 1 s; the second's guest answers at 1.2 s, within its own wait. The
    // runner and the guest count one clock, which the test moves 10 ms at a time while an eject waits.
    @Test(.timeLimit(.minutes(1))) func anEarlierEjectsWaitDoesNotEndALaterOne() async throws {
        let clock = ManualClock()
        let (runner, machine, run, _) = try await discMachine(
            drives: [DiscDrive(disc: Self.firstDisc)], guest: .ejectsOnRequest,
            timing: VirtualMachineRunner.Timing(
                heartbeatInterval: .milliseconds(20), discGuestWait: .seconds(1), clock: clock))
        machine.clock = clock
        func eject() async throws {
            let ended = Locked(false)
            let ejecting = Task {
                defer { ended.withLock { $0 = true } }
                try await runner.apply(.disc(.eject(drive: 1, force: false)))
            }
            try await drive(clock, by: .milliseconds(10)) { ended.value }
            try await ejecting.value
        }
        let started = clock.now
        try await eject()
        try await runner.apply(.disc(.insert(Self.firstDisc, drive: 1, force: false)))
        clock.advance(by: .milliseconds(500) - started.duration(to: clock.now))
        machine.guestEjectDelay = .milliseconds(700)

        try await eject()

        #expect(started.duration(to: clock.now) > .seconds(1), "the first eject's wait would have ended meanwhile")
        #expect(machine.discChanges.suffix(2) == ["ask 1", "guest ejects 1"])
        machine.finish(with: .stopped)
        await run.value
    }

    // An event about a disc that left already says nothing of the one in the drive now.
    @Test(.timeLimit(.minutes(1))) func aLateGuestEjectOfAnEarlierDiscLeavesTheNewOne() async throws {
        let (runner, machine, run, coordinator) = try await discMachine(drives: [DiscDrive(disc: Self.firstDisc)])
        let first = try #require(machine.startDiscs.disc(inDrive: 0))
        try await runner.apply(.disc(.insert(Self.secondDisc, drive: 1, force: false)))

        await runner.noteGuestEject(0, disc: first)

        #expect(await runner.assignment?.spec.discDrives == [DiscDrive(disc: Self.secondDisc)])
        #expect(!coordinator.events.contains { if case .discEjected(_, _, .guest) = $0 { true } else { false } })
        machine.finish(with: .stopped)
        await run.value
    }

    @Test(.timeLimit(.minutes(1))) func answersWithItsDrives() async throws {
        let (runner, machine, run, _) = try await discMachine(drives: [DiscDrive(disc: Self.firstDisc)])
        #expect(try await runner.discDrives() == [DiscDrive(disc: Self.firstDisc)])
        machine.finish(with: .stopped)
        await run.value
    }

    @Test(.timeLimit(.minutes(1))) func refusesADriveNumberFarOut() async throws {
        let (runner, machine, run, _) = try await discMachine()
        await #expect(throws: ServiceError.noDiscDrive(machine: spec.name, drive: .min, required: false)) {
            try await runner.apply(.disc(.eject(drive: .min, force: false)))
        }
        machine.finish(with: .stopped)
        await run.value
    }
}
