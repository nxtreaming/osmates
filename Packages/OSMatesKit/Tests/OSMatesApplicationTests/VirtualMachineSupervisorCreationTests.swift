import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// Creations, the library's listing and thumbnails (ADR-0047).
extension VirtualMachineSupervisorTests {
    func until(_ condition: () async throws -> Bool) async throws {
        for _ in 0..<300 where !(try await condition()) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await condition())
    }

    func linuxRequest(_ name: String = "dev", display: DisplaySpec? = nil) -> MachineRequest {
        MachineRequest(
            name: name, image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30, display: display)
    }

    func state(of name: String, in supervisor: VirtualMachineSupervisor) async throws -> CreationState? {
        try await supervisor.creations().first { $0.name == name }?.state
    }

    @Test func cancellingAnInstallStopsTheWorkerAndDiscardsTheStagedMachine() async throws {
        let supervisor = makeSupervisor()
        let creation = try createWindows(in: supervisor)
        let id = try await launchedWorker()
        _ = try await supervisor.checkIn(id, worker: 9, control: control)
        try await supervisor.report(.running, detail: nil, for: id)

        creation.cancel()

        await #expect(throws: CancellationError.self) { try await creation.value }
        #expect(launcher.terminated == [9])
        #expect(await store.records.isEmpty)
        #expect(await store.staged.isEmpty)
        #expect(secrets.keys.isEmpty)
        #expect(try await supervisor.creations().isEmpty)
        #expect(try await supervisor.events(after: nil, of: id, waiting: .zero).last?.kind == .deleted)
    }

    @Test func deletingACreationCancelsItsTask() async throws {
        let supervisor = makeSupervisor()
        await images.holdRequests()
        let creation = Task { try await supervisor.createMachine(linuxRequest()) }
        try await until { try await state(of: "dev", in: supervisor) != nil }

        try await supervisor.deleteMachine(named: "dev")

        await #expect(throws: CancellationError.self) { try await creation.value }
        #expect(await images.cancelledDownloads == 1, "the download stops, keeping what it fetched")
        #expect(try await supervisor.creations().isEmpty)
        #expect(await store.records.isEmpty)
        _ = try await supervisor.createMachine(linuxRequest())
    }

    @Test func installProgressReachesTheCreation() async throws {
        let supervisor = makeSupervisor()
        let request = MachineRequest(
            name: "mac", image: RestoreImage.catalogID, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30)
        let creation = Task { try await supervisor.createMachine(request) }
        let id = try await launchedWorker()
        _ = try await supervisor.checkIn(id, worker: 9, control: control)

        try await supervisor.reportProgress(0.25, for: id)
        await #expect(throws: ServiceError.self, "a worker's number is checked") {
            try await supervisor.reportProgress(.nan, for: id)
        }

        try await until {
            try await state(of: "mac", in: supervisor) == .inProgress(step: .installingMacOS(fraction: 0.25), job: nil)
        }
        try await supervisor.report(.stopped, detail: "macOS is installed.", for: id)
        _ = try await creation.value
    }

    @Test func adoptsARejoiningInstallWorkerAndCommitsWhenItStops() async throws {
        // What a daemon that restarted during Setup finds: the record, the staged machine and its worker.
        let first = makeSupervisor()
        let creation = try createWindows(in: first)
        let id = try await launchedWorker()
        let assignment = try await first.checkIn(id, worker: 9, control: control)
        try await first.report(.running, detail: nil, for: id)
        store.setConsole(Self.startsSetup, of: id)
        let record = try #require(await store.records[id])
        let staged = try #require(await store.staged[id])
        let media = store.stagingBundle(for: id).installationMedia
        creation.cancel()
        _ = try? await creation.value
        await store.record(record, received: [media: Data("ISO".utf8)])
        _ = try await store.stage(staged)

        let restarted = makeSupervisor()
        await restarted.resume()
        _ = try await restarted.rejoin(assignment, state: .running, worker: 9, control: control)

        #expect(try await state(of: "win", in: restarted) == .inProgress(step: .installingWindows, job: nil))
        #expect(try await restarted.library().machines.isEmpty, "the worker shows as its creation")
        try await restarted.report(.stopped, detail: nil, for: id)
        try await until { try await restarted.creations().isEmpty }
        #expect(await store.configurations[id]?.name == "win")
        #expect(try await restarted.events(after: nil, of: id, waiting: .zero).last?.kind == .created)
    }

    @Test func listsDownloadPhaseCreationsAsResumableAtStart() async throws {
        await store.record(MachineCreation(request: linuxRequest("download")))
        await store.record(
            MachineCreation(
                request: Self.windowsRequest, phase: .copy,
                installationFile: InstallationFileRecord(name: "Win11_Arm64.iso", size: 3)))
        var installing = Self.windowsRequest
        installing.name = "setup"
        await store.record(MachineCreation(request: installing, phase: .install))
        let supervisor = makeSupervisor(rejoinGrace: .seconds(10))

        await supervisor.resume()

        #expect(await supervisor.resumableCreations() == ["download"])
    }

    @Test func keepsAFailedCreationInterruptedAcrossARestart() async throws {
        await images.setFailure(TestFailure())
        await #expect(throws: ServiceError.self) { try await makeSupervisor().createMachine(linuxRequest()) }
        await images.setFailure(nil)

        let restarted = makeSupervisor()
        await restarted.resume()

        #expect(await restarted.resumableCreations().isEmpty, "a failure waits for Resume")
        guard case .interrupted(.failed(let reason))? = try await state(of: "dev", in: restarted) else {
            Issue.record("expected the creation interrupted by its failure")
            return
        }
        #expect(reason.contains("simulated failure"))
        _ = try await restarted.resumeCreation(named: "dev")
        #expect(await store.configurations.values.map(\.name) == ["dev"])
    }

    // Setup's worker stopped with the failure, so nothing rejoins; the reason stays what it was.
    @Test func keepsAFailedInstallationInterruptedByItsFailureAcrossARestart() async throws {
        let reason = "The firmware did not start Windows Setup."
        await store.record(MachineCreation(request: Self.windowsRequest, phase: .install, failure: reason))
        let supervisor = makeSupervisor(rejoinGrace: .milliseconds(50))

        await supervisor.resume()

        #expect(try await state(of: "win", in: supervisor) == .interrupted(.failed(reason)))
        try await Task.sleep(for: .milliseconds(200))
        #expect(try await state(of: "win", in: supervisor) == .interrupted(.failed(reason)))
        #expect(try await supervisor.events(after: nil, of: nil, waiting: .zero).isEmpty)
    }

    // A resume claims its creation before it checks the space, so that a second one finds it taken.
    @Test func refusesASecondResumeOfOneCreation() async throws {
        await store.record(MachineCreation(request: linuxRequest(), failure: "The network went away."))
        let supervisor = makeSupervisor()
        await images.holdSizes()
        let job = JobID()
        let first = Task { try await supervisor.resumeCreation(named: "dev", job: job) }
        try await until { await images.sizeQuestionsHeld == 1 }

        #expect(try await state(of: "dev", in: supervisor) == .inProgress(step: .preparing, job: job))
        #expect(await supervisor.resumableCreations().isEmpty)
        await #expect(throws: ServiceError.creationExists("dev", interrupted: false)) {
            try await supervisor.resumeCreation(named: "dev")
        }
        await images.releaseSizes()
        _ = try await first.value
        #expect(await images.requests == ["debian-13"], "the creation ran once")
    }

    // The library cannot tell a creation that runs from one that waits; the supervisor tells every caller.
    @Test func aCreationThatRunsHoldsItsNameWithoutBeingInterrupted() async throws {
        let supervisor = makeSupervisor(rejoinGrace: .seconds(10))
        _ = try await libraryMachine(supervisor, name: "source")
        await store.record(MachineCreation(request: Self.windowsRequest, phase: .install))
        await supervisor.resume()

        await #expect(throws: ServiceError.creationExists("win", interrupted: false)) {
            try await supervisor.cloneMachine(CloneRequest(source: "source", name: "win"))
        }
        var windows = Self.windowsRequest
        windows.password = "secret"
        await #expect(throws: ServiceError.creationExists("win", interrupted: false)) {
            try await supervisor.createMachine(windows, media: try Self.windowsMedia())
        }
        await store.record(MachineCreation(request: linuxRequest("left"), failure: "The network went away."))
        await #expect(throws: ServiceError.creationExists("left", interrupted: true)) {
            try await supervisor.cloneMachine(CloneRequest(source: "source", name: "left"))
        }
    }

    @Test func marksACreationWithoutItsWorkerInterruptedAfterTheGrace() async throws {
        await store.record(MachineCreation(request: Self.windowsRequest, phase: .install))
        let supervisor = makeSupervisor(rejoinGrace: .milliseconds(50))

        await supervisor.resume()

        #expect(try await state(of: "win", in: supervisor) == .inProgress(step: .installingWindows, job: nil))
        try await until { try await state(of: "win", in: supervisor) == .interrupted(.installerStopped) }
        let events = try await supervisor.events(after: nil, of: nil, waiting: .zero)
        #expect(events.map(\.kind) == [.creationInterrupted(.installerStopped)])
    }

    @Test func marksACutCopyInterruptedWithTheFileNeeded() async throws {
        await store.record(
            MachineCreation(
                request: Self.windowsRequest, phase: .copy,
                installationFile: InstallationFileRecord(name: "Win11_Arm64.iso", size: 3)))
        let supervisor = makeSupervisor()

        await supervisor.resume()

        #expect(try await state(of: "win", in: supervisor) == .interrupted(.installationFileNeeded("Win11_Arm64.iso")))
        await #expect(throws: ServiceError.installationFileNeeded("Win11_Arm64.iso")) {
            try await supervisor.resumeCreation(named: "win")
        }
    }

    @Test func listsTheLibraryWithInstallWorkersInTheirCreations() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        let creation = try createWindows(in: supervisor)
        let id = try await launchedWorker()
        _ = try await supervisor.checkIn(id, worker: 9, control: control)
        try await supervisor.report(.running, detail: nil, for: id)
        let spec = Fixtures.spec(name: "from-a-file")
        _ = try await supervisor.start(spec)

        let listing = try await supervisor.library()

        #expect(listing.machines.map(\.status.name) == ["dev", "from-a-file"])
        #expect(listing.machines.first?.configuration == machine)
        #expect(listing.machines.last?.configuration == nil)
        #expect(listing.creations.map(\.name) == ["win"])
        try await until {
            try await state(of: "win", in: supervisor) == .inProgress(step: .installingWindows, job: nil)
        }
        #expect(try await supervisor.virtualMachines().contains { $0.id == id }, "lookups still find the worker")
        creation.cancel()
        _ = try? await creation.value
    }

    @Test func aNameHeldByACreationNamesResumeAndDelete() async throws {
        let supervisor = makeSupervisor()
        await store.record(MachineCreation(request: linuxRequest("left")))
        await #expect(throws: ServiceError.creationExists("left", interrupted: true)) {
            try await supervisor.createMachine(linuxRequest("left"))
        }
        let text = ServiceError.creationExists("left", interrupted: true).description
        #expect(text.contains("vm create left --resume") && text.contains("vm delete left"))

        await images.holdRequests()
        let running = Task { try await supervisor.createMachine(linuxRequest()) }
        try await until { try await state(of: "dev", in: supervisor) != nil }
        await #expect(throws: ServiceError.creationExists("dev", interrupted: false)) {
            try await supervisor.createMachine(linuxRequest())
        }
        await images.release()
        _ = try await running.value
    }

    @Test func recordsCreatedDeletedAndCreationEvents() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        let clone = try await supervisor.cloneMachine(CloneRequest(source: "dev", name: "copy"))
        try await supervisor.deleteMachine(named: "copy")

        // The clone's disk is counted in the background, before or after its delete.
        let counted = VirtualMachineEvent.Kind.diskCounted(extents: FakeMachineStore.fragmentedLayout.extents)
        let events = try await supervisor.events(after: nil, of: nil, waiting: .zero).filter { $0.kind != counted }

        #expect(events.map(\.kind) == [.creationStarted, .created, .created, .deleted])
        #expect(events.map(\.machine) == [machine.id, machine.id, clone.id, clone.id])
    }

    @Test func refusesASettingChangeWhileACreationInstalls() async throws {
        let supervisor = makeSupervisor()
        let creation = try createWindows(in: supervisor)
        let id = try await launchedWorker()
        _ = try await supervisor.checkIn(id, worker: 9, control: control)
        try await supervisor.report(.running, detail: nil, for: id)

        await #expect(throws: ServiceError.creationExists("win", interrupted: false)) {
            _ = try await supervisor.change(.share(Self.work), of: "win")
        }
        await #expect(throws: ServiceError.creationExists("win", interrupted: false)) {
            _ = try await supervisor.change(.clipboard(.both), of: id.description)
        }
        #expect(control.appliedChanges.isEmpty)
        creation.cancel()
        _ = try? await creation.value
    }

    @Test func refusesASettingChangeOnAnInterruptedCreation() async throws {
        await store.record(MachineCreation(request: Self.windowsRequest, failure: "The network went away."))
        let supervisor = makeSupervisor()

        await #expect(throws: ServiceError.creationExists("win", interrupted: true)) {
            _ = try await supervisor.change(.share(Self.work), of: "win")
        }
    }

    // MARK: - Thumbnails

    func runningMachineWithADisplay(_ supervisor: VirtualMachineSupervisor) async throws -> MachineConfiguration {
        let machine = try await supervisor.createMachine(linuxRequest(display: DisplaySpec(width: 1280, height: 800)))
        try await run(machine, in: supervisor)
        return machine
    }

    @Test func servesTheThumbnailItTookLessThanTwoSecondsAgo() async throws {
        let supervisor = makeSupervisor()
        let machine = try await runningMachineWithADisplay(supervisor)

        let first = try #require(try await supervisor.thumbnail(of: machine.id))
        let second = try await supervisor.thumbnail(of: machine.id)

        #expect(first == second)
        #expect(control.screenshotSizes == [MachineThumbnail.maximumPixelSize])
        #expect(first.png == FakeMachineControl.png)
        #expect(await store.thumbnailWrites == 1, "the first is written into the bundle")
    }

    @Test func takesANewThumbnailOnceTheLastIsOld() async throws {
        let supervisor = makeSupervisor(thumbnailReuse: .zero)
        let machine = try await runningMachineWithADisplay(supervisor)

        _ = try await supervisor.thumbnail(of: machine.id)
        _ = try await supervisor.thumbnail(of: machine.id)

        #expect(control.screenshotSizes == [960, 960])
        #expect(await store.thumbnailWrites == 1, "the bundle's is written at most every 30 seconds")
    }

    @Test func neverReadsTheDisplayStateForAThumbnail() async throws {
        let supervisor = makeSupervisor()
        let machine = try await runningMachineWithADisplay(supervisor)

        _ = try await supervisor.thumbnail(of: machine.id)

        #expect(control.displayStateReads == 0)
    }

    @Test func writesTheThumbnailBeforeItStopsAMachine() async throws {
        let supervisor = makeSupervisor()
        let machine = try await runningMachineWithADisplay(supervisor)
        _ = try await supervisor.thumbnail(of: machine.id)

        try await supervisor.stop(machine.id)

        #expect(await store.thumbnailWrites == 2)
        #expect(launcher.terminated == [7])
    }

    // Stop is the way out of a machine whose worker hangs, so it waits for its last picture only so long.
    @Test func stopsAMachineWhoseWorkerDoesNotAnswerForItsThumbnail() async throws {
        let supervisor = makeSupervisor(finalThumbnail: .milliseconds(100))
        let machine = try await runningMachineWithADisplay(supervisor)
        control.holdScreenshots()

        try await supervisor.stop(machine.id)

        #expect(launcher.terminated == [7])
        control.releaseScreenshots()
    }

    @Test func servesAStoppedMachinesSavedThumbnail() async throws {
        let supervisor = makeSupervisor()
        let machine = try await supervisor.createMachine(linuxRequest(display: DisplaySpec(width: 1280, height: 800)))
        await library.saveThumbnail(FakeMachineControl.png, for: machine.id)

        let thumbnail = try await supervisor.thumbnail(of: machine.id)

        #expect(thumbnail?.png == FakeMachineControl.png)
        #expect(control.screenshotSizes.isEmpty)
    }

    @Test func machinesWithoutADisplayHaveNoThumbnail() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        try await run(machine, in: supervisor)

        #expect(try await supervisor.thumbnail(of: machine.id) == nil)
        #expect(control.screenshotSizes.isEmpty)
    }

    @Test func statusCarriesTheEngineLimits() async throws {
        #expect(try await makeSupervisor().status().host == .fake)
    }
}
