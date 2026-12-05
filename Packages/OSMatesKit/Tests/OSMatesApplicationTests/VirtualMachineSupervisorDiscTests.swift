import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

// A disc changes through the path of every live setting, and a shut-down library machine's is recorded for its next
// start; a suspended machine keeps the drive its memory holds (ADR-0152).
extension VirtualMachineSupervisorTests {
    static let disc = URL(filePath: "/Users/me/Downloads/osmdisc1.iso")

    func discEvents(of machine: MachineConfiguration, in supervisor: VirtualMachineSupervisor) async throws
        -> [VirtualMachineEvent.Kind]
    {
        try await supervisor.events(after: nil, of: machine.id.description, waiting: .zero).map(\.kind).filter {
            switch $0 {
            case .discInserted, .discEjected, .discUnavailable: true
            default: false
            }
        }
    }

    @Test func recordsADiscOfAStoppedMachine() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)

        let info = try await supervisor.change(.disc(.insert(Self.disc, drive: 1, force: false)), of: machine.name)
        #expect(try await library.machine(named: machine.name).disc == Self.disc)
        #expect(info.discDrives == [DiscDrive(disc: Self.disc)])
        #expect(control.appliedChanges.isEmpty, "no worker runs it")

        _ = try await supervisor.change(.disc(.eject(drive: 1, force: false)), of: machine.name)
        #expect(try await library.machine(named: machine.name).disc == nil)
        #expect(
            try await discEvents(of: machine, in: supervisor) == [
                .discInserted(drive: 1, name: "osmdisc1.iso"),
                .discEjected(drive: 1, name: "osmdisc1.iso", by: .person),
            ])
    }

    @Test func refusesRecordingADiscInAProtectedFolder() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        let inside = URL(filePath: "/fake/Machines/other.osmate/disk.img")

        await #expect(throws: ServiceError.discUnavailable(disc: "disk.img", reason: .protected)) {
            _ = try await supervisor.change(.disc(.insert(inside, drive: 1, force: false)), of: machine.name)
        }
        #expect(try await library.machine(named: machine.name).disc == nil)
    }

    // Virtualization.framework reads a clone in the bundle, which another volume cannot hold.
    @Test func refusesRecordingADiscOnAnotherVolume() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        await store.placeOnAnotherVolume(URL(filePath: "/Volumes/T7"))

        await #expect(throws: ServiceError.discUnavailable(disc: "ubuntu.iso", reason: .otherVolume)) {
            _ = try await supervisor.change(
                .disc(.insert(URL(filePath: "/Volumes/T7/ubuntu.iso"), drive: 1, force: false)), of: machine.name)
        }
        #expect(try await library.machine(named: machine.name).disc == nil)
    }

    // A machine whose disk was never written boots only from its disc, so a start without one is refused, and the
    // worker hears that a disc that does not go in fails the start (ADR-0204).
    @Test func aMachineWithAnEmptyDiskStartsOnlyFromItsDisc() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        await store.setDiskUsage(DiskUsage(size: 8 << 30, allocated: 0), of: machine.id)

        await #expect(throws: ServiceError.nothingToStartFrom(machine: "dev", disc: nil, reason: nil)) {
            _ = try await supervisor.startMachine(named: "dev")
        }
        #expect(launcher.launched.isEmpty)

        _ = try await supervisor.change(.disc(.insert(Self.disc, drive: 1, force: false)), of: "dev")
        _ = try await supervisor.startMachine(named: "dev")
        let assignment = try await supervisor.checkIn(machine.id, worker: 7, control: control)
        #expect(assignment.startsFromDisc && assignment.spec.discDrives == [DiscDrive(disc: Self.disc)])
    }

    @Test func aMachineWithAWrittenDiskStartsWithoutItsDisc() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        await store.setDiskUsage(DiskUsage(size: 8 << 30, allocated: 1 << 20), of: machine.id)

        _ = try await supervisor.startMachine(named: "dev")
        let assignment = try await supervisor.checkIn(machine.id, worker: 7, control: control)
        #expect(!assignment.startsFromDisc)
    }

    // An installation that stopped before its boot loader leaves a written disk the firmware finds nothing on: the
    // start is refused with the ISO the machine was made from, and the worker hears that its disc is needed.
    @Test func aLinuxMachineWhoseDiskHasNoBootLoaderStartsOnlyFromItsDisc() async throws {
        let supervisor = makeSupervisor()
        var machine = try await libraryMachine(supervisor)
        machine.source = ImageSource(image: MachineTemplate.linuxISOID, location: "ubuntu-26.04.1-desktop-arm64.iso")
        try await store.update(machine)
        await store.setDiskUsage(DiskUsage(size: 64 << 30, allocated: 5 << 30), of: machine.id)
        await store.setRootDiskHoldsLoader(false, of: machine.id)

        let refusal = ServiceError.nothingToStartFrom(
            machine: "dev", disc: "ubuntu-26.04.1-desktop-arm64.iso", reason: nil)
        await #expect(throws: refusal) {
            _ = try await supervisor.startMachine(named: "dev")
        }
        #expect(launcher.launched.isEmpty)
        #expect(refusal.explanation.actions == [.insertDisc(machine: "dev")])

        _ = try await supervisor.change(.disc(.insert(Self.disc, drive: 1, force: false)), of: "dev")
        _ = try await supervisor.startMachine(named: "dev")
        let assignment = try await supervisor.checkIn(machine.id, worker: 7, control: control)
        #expect(assignment.startsFromDisc)
    }

    // A disk the check cannot read starts as it did, and only a Linux machine's disk is searched.
    @Test(arguments: [Bool?.none, true])
    func aDiskWithALoaderOrNoAnswerStartsWithoutItsDisc(holds: Bool?) async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        await store.setDiskUsage(DiskUsage(size: 64 << 30, allocated: 5 << 30), of: machine.id)
        await store.setRootDiskHoldsLoader(holds, of: machine.id)

        _ = try await supervisor.startMachine(named: "dev")
        let assignment = try await supervisor.checkIn(machine.id, worker: 7, control: control)
        #expect(!assignment.startsFromDisc)
    }

    // The worker's report of a disc that did not open is worded as the refusal, with its action (ADR-0104).
    @Test func wordsAStartWhoseNeededDiscDidNotOpen() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        await store.setDiskUsage(DiskUsage(size: 8 << 30, allocated: 0), of: machine.id)
        _ = try await supervisor.change(.disc(.insert(Self.disc, drive: 1, force: false)), of: "dev")
        _ = try await supervisor.startMachine(named: "dev")
        _ = try await supervisor.checkIn(machine.id, worker: 7, control: control)

        let failure = StartFailure.nothingToStartFrom(disc: "osmdisc1.iso", reason: .missing)
        try await supervisor.report(.failed, detail: failure.description, startFailure: failure, for: machine.id)

        let status = try await supervisor.info(of: "dev").status
        let expected = ServiceError.nothingToStartFrom(machine: "dev", disc: "osmdisc1.iso", reason: .missing)
        #expect(status.state == .failed && status.failure == expected.explanation)
        #expect(try await library.machine(named: "dev").disc == Self.disc, "the record stays")
    }

    @Test func refusesADiscChangeWhileSuspended() async throws {
        let supervisor = makeSupervisor()
        let machine = try await suspended(supervisor)

        await #expect(throws: ServiceError.discNotNow(machine: machine.name, .suspended)) {
            _ = try await supervisor.change(.disc(.insert(Self.disc, drive: 1, force: false)), of: machine.name)
        }
        #expect(try await library.machine(named: machine.name).disc == nil)
    }

    @Test func refusesADiscChangeOfACreation() async throws {
        let supervisor = makeSupervisor()
        let creation = try createWindows(in: supervisor)
        let id = try await launchedWorker()
        _ = try await supervisor.checkIn(id, worker: 9, control: control)

        await #expect(throws: ServiceError.creationExists("win", interrupted: false)) {
            _ = try await supervisor.change(.disc(.eject(drive: 1, force: true)), of: "win")
        }
        try await supervisor.report(.running, detail: nil, for: id)
        // The guest's own eject of Setup's disc is an event, and nothing is recorded of the staged machine.
        try await supervisor.record(.discEjected(drive: 1, name: "unattend.iso", by: .guest), for: id)
        store.setConsole(Self.startsSetup, of: id)
        try await supervisor.report(.stopped, detail: nil, for: id)
        launcher.exit(9)
        let machine = try await creation.value
        #expect(machine.disc == nil)
    }

    @Test func refusesARequiredDrive() async throws {
        let supervisor = makeSupervisor()
        var spec = Fixtures.spec(name: "from-a-file")
        spec.discDrives = [DiscDrive(), DiscDrive(disc: URL(filePath: "/Users/me/tools.iso"), isRequired: true)]
        _ = try await supervisor.start(spec)
        _ = try await supervisor.checkIn(spec.id, worker: 7, control: control)
        try await supervisor.report(.running, detail: nil, for: spec.id)

        await #expect(throws: ServiceError.noDiscDrive(machine: "from-a-file", drive: 2, required: true)) {
            _ = try await supervisor.change(.disc(.eject(drive: 2, force: true)), of: "from-a-file")
        }
        await #expect(throws: ServiceError.noDiscDrive(machine: "from-a-file", drive: 3, required: false)) {
            _ = try await supervisor.change(.disc(.eject(drive: 3, force: false)), of: "from-a-file")
        }
        #expect(control.appliedChanges.isEmpty)
    }

    @Test func aSpecFileMachineChangesItsDiscOnlyWhileItRuns() async throws {
        let supervisor = makeSupervisor()
        var spec = Fixtures.spec(name: "from-a-file")
        spec.discDrives = [DiscDrive()]
        _ = try await supervisor.start(spec)
        _ = try await supervisor.checkIn(spec.id, worker: 7, control: control)
        try await supervisor.report(.running, detail: nil, for: spec.id)

        let info = try await supervisor.change(.disc(.insert(Self.disc, drive: 1, force: false)), of: "from-a-file")
        #expect(control.appliedChanges == [.disc(.insert(Self.disc, drive: 1, force: false))])
        #expect(info.discDrives == [DiscDrive(disc: Self.disc)], "the running machine's, as its worker has it")

        // Once stopped it keeps nothing for a next start: osmatesd forgets it, or refuses while it still lists it.
        try await supervisor.report(.stopped, detail: nil, for: spec.id)
        await #expect(throws: ServiceError.self) {
            _ = try await supervisor.change(.disc(.eject(drive: 1, force: false)), of: "from-a-file")
        }
        #expect(control.appliedChanges.count == 1)
    }

    @Test func sendsADiscChangeToTheWorkerAndRecordsIt() async throws {
        let supervisor = makeSupervisor()
        let machine = try await windowsMachine(supervisor)
        try await run(machine, in: supervisor)

        let info = try await supervisor.change(.disc(.insert(Self.disc, drive: 1, force: false)), of: machine.name)
        #expect(control.appliedChanges == [.disc(.insert(Self.disc, drive: 1, force: false))])
        #expect(try await library.machine(named: machine.name).disc == Self.disc)
        #expect(info.discDrives == [DiscDrive(disc: Self.disc)])
    }

    @Test(arguments: [
        ServiceError.discNotNow(machine: "dev", .atStart),
        .discHeldByGuest(machine: "dev", disc: "osmdisc1.iso", system: .linux, change: .eject(drive: 1, force: false)),
    ])
    func aChangeTheWorkerRefusesIsNotRecorded(refusal: ServiceError) async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        _ = try await supervisor.change(.disc(.insert(Self.disc, drive: 1, force: false)), of: machine.name)
        try await run(machine, in: supervisor)

        control.settingRefusal = refusal
        await #expect(throws: refusal) {
            _ = try await supervisor.change(.disc(.eject(drive: 1, force: false)), of: machine.name)
        }
        #expect(try await library.machine(named: machine.name).disc == Self.disc, "the record is as it was")
    }

    @Test(arguments: [true, false])
    func aGuestEjectClearsTheRecordedDisc(workerAnswers: Bool) async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        _ = try await supervisor.change(.disc(.insert(Self.disc, drive: 1, force: false)), of: machine.name)
        try await run(machine, in: supervisor)
        control.discDrivesAnswer = workerAnswers ? [DiscDrive()] : nil

        try await supervisor.record(.discEjected(drive: 1, name: "osmdisc1.iso", by: .guest), for: machine.id)
        try await eventually { try await self.library.machine(named: machine.name).disc == nil }
        #expect(try await supervisor.info(of: machine.name, includingSpace: false).discDrives == [DiscDrive()])
    }

    @Test func aPersonsEjectTheWorkerRecordsLeavesTheRecordToTheChange() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        _ = try await supervisor.change(.disc(.insert(Self.disc, drive: 1, force: false)), of: machine.name)
        try await run(machine, in: supervisor)

        try await supervisor.record(.discEjected(drive: 1, name: "osmdisc1.iso", by: .forced), for: machine.id)
        try await Task.sleep(for: .milliseconds(100))
        #expect(try await library.machine(named: machine.name).disc == Self.disc)
    }

    // A guest's eject of the disc a change replaced comes late: the worker has the new disc, which stays recorded.
    @Test func aLateGuestEjectLeavesTheDiscAChangePutIn() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        _ = try await supervisor.change(.disc(.insert(Self.disc, drive: 1, force: false)), of: machine.name)
        try await run(machine, in: supervisor)
        let second = URL(filePath: "/Users/me/Downloads/osmdisc2.iso")
        control.discDrivesAnswer = [DiscDrive(disc: second)]
        control.settingDelay = .milliseconds(300)
        let change = Task { try await supervisor.change(.disc(.insert(second, drive: 1, force: false)), of: "dev") }
        try await eventually { self.control.requestedChanges.count == 1 }

        try await supervisor.record(.discEjected(drive: 1, name: "osmdisc1.iso", by: .guest), for: machine.id)
        _ = try await change.value
        try await eventually { self.control.discDrivesAsked > 0 }
        try await Task.sleep(for: .milliseconds(100))
        #expect(try await library.machine(named: machine.name).disc == second)
        #expect(
            try await supervisor.info(of: machine.name, includingSpace: false).discDrives == [DiscDrive(disc: second)])
    }

    // A change that failed after its worker took the old disc out leaves the record as the worker has it.
    @Test func aFailedChangeTakesTheWorkersDrives() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        _ = try await supervisor.change(.disc(.insert(Self.disc, drive: 1, force: false)), of: machine.name)
        try await run(machine, in: supervisor)
        control.settingRefusal = .discUnavailable(disc: "osmdisc2.iso", reason: .unreadable("it timed out"))
        control.discDrivesAnswer = [DiscDrive()]

        await #expect(throws: ServiceError.self) {
            _ = try await supervisor.change(
                .disc(.insert(URL(filePath: "/Users/me/osmdisc2.iso"), drive: 1, force: false)), of: machine.name)
        }
        try await eventually { try await self.library.machine(named: machine.name).disc == nil }
    }

    // The guest ejected the disc while its worker was away from osmatesd, restarted or not: the rejoin records the
    // worker's drives.
    @Test(arguments: [true, false])
    func aRejoinRecordsTheWorkersDrives(restarted: Bool) async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        _ = try await supervisor.change(.disc(.insert(Self.disc, drive: 1, force: false)), of: machine.name)
        let spec = library.spec(for: try await library.machine(named: machine.name))
        if !restarted {
            try await run(machine, in: supervisor)
        }
        control.discDrivesAnswer = [DiscDrive()]

        let renewed = try await (restarted ? makeSupervisor() : supervisor).rejoin(
            MachineAssignment(spec: spec), state: .running, worker: 4242, control: control)

        #expect(renewed.spec.discDrives == [DiscDrive()])
        #expect(try await library.machine(named: machine.name).disc == nil)
    }

    @Test func anUnavailableDiscClearsTheRecordedDisc() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        _ = try await supervisor.change(.disc(.insert(Self.disc, drive: 1, force: false)), of: machine.name)
        try await run(machine, in: supervisor)

        try await supervisor.record(
            .discUnavailable(drive: 1, name: "osmdisc1.iso", reason: DiscRefusal.link.description), for: machine.id)
        try await eventually { try await self.library.machine(named: machine.name).disc == nil }
        #expect(
            try await discEvents(of: machine, in: supervisor).last
                == .discUnavailable(drive: 1, name: "osmdisc1.iso", reason: DiscRefusal.link.description))
    }

    // Virtualization.framework opens a clone by its path, so the guest must reach neither its folder nor one that
    // holds it through a writable share: a library machine's clones are in its bundle, a spec file's machine's in
    // OSMates' caches, for a start's discs and a live insert's alike.
    @Test func aRunsDiscClonesAreWhereNoShareReaches() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        _ = try await supervisor.startMachine(named: machine.name)
        let inLibrary = try await supervisor.checkIn(machine.id, worker: 7, control: control)
        var spec = Fixtures.spec(name: "from-a-file")
        spec.discDrives = [DiscDrive()]
        _ = try await supervisor.start(spec)
        let fromFile = try await supervisor.checkIn(spec.id, worker: 8, control: control)

        #expect(inLibrary.discClones == store.bundle(for: machine.id).discs)
        #expect(
            fromFile.discClones
                == Self.specFileDiscClones.appending(path: spec.id.description, directoryHint: .isDirectory))
        for assignment in [inLibrary, fromFile] {
            let clones = try #require(assignment.discClones)
            for folder in [clones, clones.deletingLastPathComponent()] {
                let share = SharedFolder(name: "x", folder: folder, readOnly: false)
                #expect(throws: SharedFolderError.self, "\(folder.path)") {
                    try SharedFolder.validate([share], outside: assignment.protectedFolders)
                }
                #expect(throws: ServiceError.self) { try library.checkShares([share]) }
            }
        }
    }

    @Test func aStartGivesTheWorkerTheRecordedDisc() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        _ = try await supervisor.change(.disc(.insert(Self.disc, drive: 1, force: false)), of: machine.name)
        _ = try await supervisor.startMachine(named: machine.name)
        let assignment = try await supervisor.checkIn(machine.id, worker: 7, control: control)
        #expect(assignment.spec.discDrives == [DiscDrive(disc: Self.disc)])
    }
}
