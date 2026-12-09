import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesPresentation
import OSMatesTesting
import Testing

// When the window's Insert Disc…, Change Disc… and Eject are on, and what the window and the library send (ADR-0152).
@Suite struct MachineCommandsDiscTests {
    static let drive = [DiscDrive()]

    func commands(
        _ state: VirtualMachineState, takesDiscs: Bool = true, changing: Bool = false,
        drives: [DiscDrive]? = drive, origin: MachineTraits.Origin? = .library(isEphemeral: false)
    ) -> MachineCommands {
        var report = MachineReport(
            state: state, discDrives: drives, takesDiscs: takesDiscs, isChangingDisc: changing)
        if state == .paused { report.pauseReason = .person }
        return MachineCommands(report, traits: MachineTraits(engine: .hypervisor, system: .windows, origin: origin))
    }

    @Test func aRunThatTakesDiscsAndAShutDownLibraryMachineChangeTheirDisc() {
        #expect(commands(.running).canChangeDisc)
        #expect(commands(.stopped).canChangeDisc && commands(.failed).canChangeDisc)
    }

    @Test func eachOtherStateSaysWhy() {
        #expect(commands(.running, takesDiscs: false).discBlock == .atStart)
        #expect(commands(.paused).discBlock == .paused)
        #expect(commands(.starting).discBlock == .starting)
        #expect(commands(.stopping).discBlock == .stopping)
        #expect(commands(.suspended).discBlock == .suspended)
        #expect(commands(.running, changing: true).discBlock == .changing)
        #expect(commands(.stopped, origin: .specFile).discBlock == .fromSpecFile)
        #expect(commands(.running, origin: .installation).discBlock == .creating)
        #expect(!commands(.running, drives: []).canChangeDisc, "no drive")
        #expect(!commands(.stopped, origin: .library(isEphemeral: true)).canChangeDisc)
    }
}

extension MachineWindowModelTests {
    // The last of osmatesd's events of the machine, which `untilRecorded` waits after.
    func events(of name: String) async throws -> UInt64 {
        try await supervisor.events(after: nil, of: name, waiting: .zero).last?.sequence ?? 0
    }

    // osmatesd records a disc event in a settings turn of its own, then tells it: looked at again at each of the
    // machine's events, never on a timer, until the test's time limit.
    func untilRecorded(
        _ name: String = "dev", after sequence: UInt64, sourceLocation: SourceLocation = #_sourceLocation,
        _ holds: (MachineInfo) -> Bool
    ) async throws {
        var after = sequence
        while !Task.isCancelled, !holds(try await supervisor.info(of: name)) {
            after = try await supervisor.events(after: after, of: name, waiting: .seconds(30)).last?.sequence ?? after
        }
        try #require(holds(try await supervisor.info(of: name)), sourceLocation: sourceLocation)
    }

    @Test func insertAndEjectGoThroughOsmatesd() async throws {
        let (model, machine, run) = try await running()
        let disc = URL(filePath: "/Users/me/osmdisc1.iso")

        try await model.insertDisc(disc)
        #expect(control.appliedChanges == [.disc(.insert(disc, drive: 1, force: false))])
        try await model.ejectDisc()
        #expect(control.appliedChanges.last == .disc(.eject(drive: 1, force: false)))
        #expect(!model.isChangingDisc)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func aHeldDiscsErrorCarriesItsAction() async throws {
        let (model, machine, run) = try await running()
        let held = ServiceError.discHeldByGuest(
            machine: "dev", disc: "osmdisc1.iso", system: .linux, change: .eject(drive: 1, force: false))
        control.settingRefusal = held

        await #expect(throws: held) { try await model.ejectDisc() }
        let alert = model.recoverable(title: "The disc could not be ejected", held)
        let anyway = RecoveryAction.changeDiscAnyway(machine: "dev", .eject(drive: 1, force: true))
        #expect(alert.actions == [anyway])
        control.settingRefusal = nil
        #expect(try await model.perform(anyway, forThePerson: true) == nil)
        #expect(control.appliedChanges.last == .disc(.eject(drive: 1, force: true)))
        machine.finish(with: .stopped)
        await run.value
    }

    // The stopped window holds its runner until a new start replaces it: the run's disc closes with the machine, and
    // the window still shows its drive.
    @Test func aWindowKeptAfterTheStopHoldsNoDisc() async throws {
        let images = FakeDiscImages()
        let disc = URL(filePath: "/Users/me/osmdisc1.iso")
        let configuration = try await supervisor.createMachine(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        _ = try await supervisor.startMachine(named: "dev")
        var spec = VirtualMachineSpec(
            id: configuration.id, name: "dev", cpuCount: 2, memorySize: 2 << 30,
            boot: .uefi(UEFIBoot(variableStore: URL(filePath: "/dev/nvram.bin"))), guestSystem: .linux)
        spec.discDrives = [DiscDrive(disc: disc)]
        let model: MachineWindowModel
        do {
            let (window, machine, run) = try await self.window(of: spec, discImages: images)
            model = window
            #expect(images.openDiscs == 1)
            try await stop(window, machine, run)
        }
        await model.releaseMachine()

        #expect(images.openDiscs == 0)
        #expect(!(await model.machineIsRunning))
        #expect(model.report.discDrives == [DiscDrive(disc: disc)])
    }

    // A window kept after the stop follows osmatesd's record of the drive, which the library and the command line
    // change too.
    @Test func aStoppedWindowFollowsAChangeFromElsewhere() async throws {
        let (model, machine, run) = try await running()
        try await stop(model, machine, run)
        let waiting = Task { try await model.waitUntilReplaced() }
        defer { waiting.cancel() }
        let disc = URL(filePath: "/Users/me/osmdisc1.iso")
        #expect(model.disc == nil)

        _ = try await supervisor.change(.disc(.insert(disc, drive: 1, force: false)), of: "dev")
        try await observing { model.disc == disc }
        _ = try await supervisor.change(.disc(.eject(drive: 1, force: false)), of: "dev")
        try await observing { model.disc == nil }
    }

    // The run's report after an insert from here supersedes it: a guest that ejected the disc before the stop leaves
    // the drive empty, as osmatesd records it.
    @Test func aGuestsEjectBeforeTheStopOutlastsAnInsertFromHere() async throws {
        let disc = URL(filePath: "/Users/me/osmdisc1.iso")
        let configuration = try await supervisor.createMachine(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        _ = try await supervisor.startMachine(named: "dev")
        var spec = VirtualMachineSpec(
            id: configuration.id, name: "dev", cpuCount: 2, memorySize: 2 << 30,
            boot: .uefi(UEFIBoot(variableStore: URL(filePath: "/dev/nvram.bin"))), guestSystem: .linux)
        spec.discDrives = [DiscDrive(disc: disc)]
        let (model, machine, run) = try await window(of: spec, discImages: FakeDiscImages())
        try await model.insertDisc(disc)

        machine.guestEjects(0)
        try await observing { model.report.discDrives == [DiscDrive()] }
        control.discDrivesAnswer = [DiscDrive()]
        let recorded = try await events(of: "dev")
        try await supervisor.record(.discEjected(drive: 1, name: "osmdisc1.iso", by: .guest), for: spec.id)
        try await untilRecorded(after: recorded) { $0.configuration?.disc == nil }
        try await stop(model, machine, run)
        #expect(model.disc == nil)

        let waiting = Task { try await model.waitUntilReplaced() }
        defer { waiting.cancel() }
        try await Task.sleep(for: .milliseconds(300))
        #expect(model.disc == nil)
    }

    @Test func aRefusedChoiceIsNotSent() async throws {
        let supervisor = supervisor
        let configuration = try await supervisor.createMachine(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        let spec = VirtualMachineSpec(
            id: configuration.id, name: "dev", cpuCount: 2, memorySize: 2 << 30,
            boot: .uefi(UEFIBoot(variableStore: URL(filePath: "/dev/nvram.bin"))), guestSystem: .linux)
        let runner = VirtualMachineRunner(
            id: spec.id, worker: 7, coordinator: FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec)),
            engine: engine, hostNetwork: FakeHostNetwork(), guestAgents: .success(FakeGuestAgent.packages))
        let refusal = ServiceError.discUnavailable(disc: "link.iso", reason: .link)
        let model = MachineWindowModel(
            spec: spec, runner: runner, service: supervisor, worker: 7, discChoice: { _ in throw refusal })
        await #expect(throws: refusal) { try await model.insertDisc(URL(filePath: "/Users/me/link.iso")) }
        #expect(try await supervisor.info(of: "dev", includingSpace: false).configuration?.disc == nil)
    }
}

extension LibraryModelTests {
    @Test func insertsADiscIntoAShutDownMachineAndEjectsIt() async throws {
        let dev = try await machine("dev")
        let model = makeModel()
        let running = try await run(model)
        let disc = URL(filePath: "/Users/me/osmdisc1.iso")
        let item = try #require(item(model, "dev"))
        #expect(model.discBlock(of: item) == nil && item.disc == nil)

        await model.insertDisc(disc, into: item)
        try await observing { self.item(model, "dev")?.disc == disc }
        #expect(model.failure == nil)
        await model.ejectDisc(of: try #require(self.item(model, "dev")))
        try await observing { self.item(model, "dev")?.disc == nil }
        #expect(try await library.machine(named: dev.name).disc == nil)
        running.cancel()
    }

    // osmatesd's answer to the change shows in the row before any listing comes.
    @Test func aConfirmedDiscShowsBeforeTheNextListing() async throws {
        _ = try await machine("dev")
        let model = makeModel()
        #expect(await model.load())
        let disc = URL(filePath: "/Users/me/osmdisc1.iso")
        service.holdListings(1)
        let item = try #require(item(model, "dev"))
        let inserting = Task { await model.insertDisc(disc, into: item) }
        try #require(await service.untilHeldListings(1))
        #expect(self.item(model, "dev")?.disc == disc)
        service.releaseListings()
        await inserting.value
        #expect(self.item(model, "dev")?.disc == disc && model.failure == nil)
    }

    // A listing read before the disc change answers late and is dropped.
    @Test func anOlderListingDoesNotUndoADiscChange() async throws {
        _ = try await machine("dev")
        let model = makeModel()
        #expect(await model.load())
        model.selection = try #require(item(model, "dev")).id
        let disc = URL(filePath: "/Users/me/osmdisc1.iso")

        service.holdListings(1)
        let readBefore = Task { try await model.reloadListing() }
        try #require(await service.untilHeldListings(1))
        await model.insertDisc(disc, into: try #require(item(model, "dev")))
        #expect(model.selectedItem?.disc == disc)
        service.releaseListings()
        try await readBefore.value
        #expect(model.selectedItem?.disc == disc, "the listing read before the insert is dropped")

        service.holdListings(1)
        let readBeforeEject = Task { try await model.reloadListing() }
        try #require(await service.untilHeldListings(1))
        await model.ejectDisc(of: try #require(item(model, "dev")))
        #expect(model.selectedItem?.disc == nil)
        service.releaseListings()
        try await readBeforeEject.value
        #expect(model.selectedItem?.disc == nil, "the listing read before the eject is dropped")
        #expect(model.failure == nil)
    }

    @Test func aDiscChangeSaysWhyNotPerState() async throws {
        let dev = try await machine("dev")
        await store.suspend(
            dev.id, Suspension(savedAt: .now, hostBuild: nil, bytes: 1 << 30, flushed: true, networkPath: .direct))
        let model = makeModel()
        let running = try await run(model)
        let suspended = try #require(item(model, "dev"))
        #expect(model.discBlock(of: suspended) == .suspended)
        await model.insertDisc(URL(filePath: "/Users/me/osmdisc1.iso"), into: suspended)
        #expect(try await library.machine(named: "dev").disc == nil, "nothing was sent")
        running.cancel()
    }

    @Test func aRefusedChoiceIsReported() async throws {
        _ = try await machine("dev")
        let refusal = ServiceError.discUnavailable(disc: "link.iso", reason: .link)
        let model = LibraryModel(
            service: service, jobs: jobs, reconnections: reconnections, ssh: ssh.setup(), timing: Self.modelTiming,
            activation: activation.activation, discChoice: { _ in throw refusal })
        let running = try await run(model)
        await model.insertDisc(URL(filePath: "/Users/me/link.iso"), into: try #require(item(model, "dev")))
        #expect(model.failure?.action == .disc && model.failure?.machine == "dev")
        running.cancel()
    }

    // osmatesd records a guest's eject after the event, in its own turn, while the worker answers late: the row shows
    // it once recorded.
    @Test func aGuestsEjectEmptiesTheRowOnceRecorded() async throws {
        let dev = try await machine("dev")
        let disc = URL(filePath: "/Users/me/osmdisc1.iso")
        _ = try await supervisor.change(.disc(.insert(disc, drive: 1, force: false)), of: dev.name)
        try await runMachine(dev)
        let model = makeModel()
        let running = try await run(model)
        #expect(item(model, "dev")?.disc == disc)
        control.discDrivesAnswer = [DiscDrive()]
        control.hang("discDrives")

        try await supervisor.record(.discEjected(drive: 1, name: "osmdisc1.iso", by: .guest), for: dev.id)
        try #require(await control.untilHeld("discDrives", 1))
        try await Task.sleep(for: .milliseconds(300))
        control.answer("discDrives")
        try await observing { self.item(model, "dev")?.disc == nil }
        #expect(try await library.machine(named: dev.name).disc == nil)
        running.cancel()
    }

    // A change from the command line while the machine runs: the worker's event comes before osmatesd records it.
    @Test func aChangeWhileItRunsShowsInTheRow() async throws {
        let dev = try await machine("dev")
        try await runMachine(dev)
        let model = makeModel()
        let running = try await run(model)
        let disc = URL(filePath: "/Users/me/osmdisc1.iso")

        _ = try await supervisor.change(.disc(.insert(disc, drive: 1, force: false)), of: dev.name)
        try await observing { self.item(model, "dev")?.disc == disc }
        running.cancel()
    }

    @Test func performsChangeDiscAnyway() async throws {
        let dev = try await machine("dev")
        let disc = URL(filePath: "/Users/me/osmdisc1.iso")
        _ = try await supervisor.change(.disc(.insert(disc, drive: 1, force: false)), of: dev.name)
        try await runMachine(dev)
        let model = makeModel()
        let running = try await run(model)
        #expect(await model.perform(.changeDiscAnyway(machine: "dev", .eject(drive: 1, force: true))) == nil)
        #expect(control.appliedChanges.last == .disc(.eject(drive: 1, force: true)))
        running.cancel()
    }
}
