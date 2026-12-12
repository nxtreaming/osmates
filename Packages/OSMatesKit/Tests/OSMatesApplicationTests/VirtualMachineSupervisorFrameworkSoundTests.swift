import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// ADR-0144 points 3, 4, 8 and 9: osmatesd fixes a macOS run's streams at its launch, keeps setting changes for the next
// start, and gives saved memory the streams it was saved with, as the framework restores no other. The memory's network
// path goes with them (ADR-0086 decision 3).
@Suite(.timeLimit(.minutes(1))) struct VirtualMachineSupervisorFrameworkSoundTests {
    // Leases expire at the test's time; the supervisor's clock never moves, so the lease watch sweeps only as it starts.
    let leaseTime = Locked(Date.now)
    let leaseWatch = ManualClock()
    let world: UpdateWorld

    init() {
        var timing = UpdateWorld.timing
        timing.leaseTime = { [leaseTime] in leaseTime.value }
        timing.clock = leaseWatch
        world = UpdateWorld(timing: timing)
    }

    var supervisor: VirtualMachineSupervisor { world.supervisor }

    static let recording = SoundSettings(muted: false, microphone: true)

    func mac(_ name: String = "mac", sound: SoundSettings? = recording) async throws -> MachineConfiguration {
        var machine = MachineConfiguration(
            name: name, operatingSystem: .macOS, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
            network: .nat(macAddress: MACAddress.randomLocallyAdministered()),
            display: DisplaySpec(width: 1920, height: 1200, scale: 2), account: GuestAccount(user: "ana"),
            sound: sound)
        machine.snapshotPolicy = SnapshotPolicy.none
        try await world.store.update(machine)
        return machine
    }

    func checkIn(_ machine: MachineConfiguration, worker: Int32 = 7, control: FakeMachineControl = FakeMachineControl())
        async throws -> MachineAssignment
    {
        let assignment = try await supervisor.checkIn(machine.id, worker: worker, control: control)
        try await supervisor.report(.running, detail: nil, for: machine.id)
        return assignment
    }

    func start(_ machine: MachineConfiguration, worker: Int32 = 7, control: FakeMachineControl = FakeMachineControl())
        async throws -> MachineAssignment
    {
        _ = try await supervisor.startMachine(named: machine.name)
        return try await checkIn(machine, worker: worker, control: control)
    }

    func holder() -> LeaseHolder {
        let session = world.processes.owner(4242) ?? MachineOwner(processIdentifier: 4242, startedAt: .now)
        return LeaseHolder(session: .process(session), clientKey: "claude", name: "claude", displayName: "“claude”")
    }

    func memorySnapshot(
        of machine: MachineConfiguration, sound: FrameworkSound?, path: SavedNetworkPath = .direct
    ) async throws -> SnapshotRecord {
        var warm = SnapshotRecord(
            name: "warm", includesMemory: true, hostBuild: "26A434", hardware: machine.hardware, networkPath: path)
        warm.frameworkSound = sound
        warm.discController = true
        try await world.store.commitSnapshot(warm, screen: nil, of: machine.id)
        return warm
    }

    // A Linux desktop's run takes its streams the same way; a Linux server's has none (ADR-0144 point 10).
    @Test func aLinuxDesktopsLaunchSetsTheRunsSoundAndAServersHasNone() async throws {
        func linux(_ name: String, sound: SoundSettings?) async throws -> MachineConfiguration {
            var machine = MachineConfiguration(
                name: name, cpuCount: 4, memorySize: 4 << 30, diskSize: 32 << 30,
                network: .nat(macAddress: MACAddress.randomLocallyAdministered()),
                display: DisplaySpec(width: 1280, height: 800), account: GuestAccount(user: "ana"), sound: sound)
            machine.snapshotPolicy = SnapshotPolicy.none
            try await world.store.update(machine)
            return machine
        }
        let desktop = try await linux("desk", sound: .standard)
        let server = try await linux("server", sound: nil)
        let control = FakeMachineControl()

        let desktops = try await start(desktop, control: control)
        let servers = try await start(server, worker: 8)
        control.soundStatusFailure = .workerNotReady(desktop.name)

        #expect(desktops.spec.sound == .standard)
        #expect(desktops.spec.frameworkSound == FrameworkSound(plays: true, records: false))
        let sound = try #require(try await supervisor.info(of: "desk").sound)
        #expect(sound.thisRun == desktops.spec.frameworkSound && sound.microphone == .off)
        #expect(servers.spec.sound == nil && servers.spec.frameworkSound == nil)
        #expect(try await supervisor.info(of: "server").sound == nil)
    }

    @Test func aLaunchSetsTheRunsSound() async throws {
        let mac = try await mac()

        let assignment = try await start(mac)

        #expect(assignment.spec.sound == Self.recording)
        #expect(assignment.spec.frameworkSound == FrameworkSound(plays: true, records: true))
        let snapshot = try await supervisor.createSnapshot(of: "mac", named: "now", includingMemory: true)
        #expect(snapshot.frameworkSound == assignment.spec.frameworkSound, "the record's, which memory keeps")
    }

    @Test(arguments: [false, true]) func aLaunchUnderALeaseLeavesTheInputOut(paused: Bool) async throws {
        let mac = try await mac()
        _ = try await supervisor.takeControl(of: mac.id, for: holder())
        if paused {
            _ = try await supervisor.control(.pause, of: "mac")
            #expect(try await supervisor.info(of: "mac").control?.isPaused == true)
        }

        let assignment = try await start(mac)

        #expect(assignment.spec.frameworkSound == FrameworkSound(plays: true, records: false))
    }

    // A lease that ran out before the launch holds nothing, though no sweep came between (ADR-0144 point 3).
    @Test func anExpiredLeaseDoesNotHoldTheInput() async throws {
        let mac = try await mac()
        let spec = try await world.library.startSpec(for: mac)
        let lease = MachineLease(
            machine: mac.id, holder: holder(), acquiredAt: leaseTime.value, length: MachineLease.minutes.lowerBound)
        let rejoined = try await supervisor.rejoin(
            MachineAssignment(spec: spec, control: lease), state: .running, worker: 7, control: FakeMachineControl())
        #expect(rejoined.control == lease, "adopted before it expires")
        try await eventually(timeout: .seconds(20)) { leaseWatch.sleepers == 1 }
        try await supervisor.report(WorkerReport(.stopped, worker: 7), for: mac.id)
        leaseTime.withLock { $0 = lease.expiresAt }

        _ = try await supervisor.startMachine(named: mac.name)
        let assignment = try await checkIn(mac, worker: 8)

        #expect(assignment.spec.frameworkSound?.records == true)
        #expect(leaseWatch.sleepers == 1, "the watch still sleeps: no sweep came between")
    }

    // A worker that does not answer leaves `vm info` the run's streams, which still record (ADR-0144 point 9).
    @Test func infoWithoutTheWorkersAnswerKeepsTheRunsMicrophone() async throws {
        let mac = try await mac()
        let control = FakeMachineControl()
        _ = try await start(mac, control: control)
        _ = try await supervisor.change(.microphone(false), of: "mac")
        control.soundStatusFailure = .workerNotReady(mac.name)

        let sound = try #require(try await supervisor.info(of: "mac").sound)

        #expect(sound.thisRun?.records == true && sound.microphone == .untilStop)
    }

    // The worker reports the source it could build beside osmatesd's choice, which a memory snapshot keeps so that the
    // restore builds that set again (ADR-0144 point 8).
    @Test func aMemorySnapshotKeepsTheSourceTheWorkerBuilt() async throws {
        let mac = try await mac()
        _ = try await supervisor.startMachine(named: "mac")
        _ = try await supervisor.checkIn(mac.id, worker: 7, control: FakeMachineControl())
        try await supervisor.report(
            WorkerReport(
                .running, worker: 7, frameworkSound: FrameworkSound(plays: false, records: true, source: false)),
            for: mac.id)

        let snapshot = try await supervisor.createSnapshot(of: "mac", named: "warm", includingMemory: true)

        #expect(snapshot.frameworkSound == FrameworkSound(plays: true, records: true, source: false))
    }

    // Whatever a spec file says of the streams, osmatesd decides them; Linux sound is not supported yet (ADR-0144 point 10).
    @Test func aSpecFilesFrameworkSoundIsReplaced() async throws {
        var spec = VirtualMachineSpec(
            name: "file-mac", cpuCount: 4, memorySize: 8 << 30,
            boot: .macOS(MacOSBoot(hardwareModel: URL(filePath: "/hw"), auxiliaryStorage: URL(filePath: "/aux"))),
            disks: [DiskSpec(image: URL(filePath: "/disk.img"))], display: DisplaySpec(width: 1920, height: 1200))
        spec.frameworkSound = FrameworkSound(plays: true, records: true)
        var linux = Fixtures.spec()
        linux.frameworkSound = FrameworkSound(plays: true, records: true)

        _ = try await supervisor.start(spec)
        let mac = try await supervisor.checkIn(spec.id, worker: 7, control: FakeMachineControl())
        _ = try await supervisor.start(linux)
        let kernel = try await supervisor.checkIn(linux.id, worker: 8, control: FakeMachineControl())

        #expect(mac.spec.frameworkSound == FrameworkSound(.quiet, leased: false))
        #expect(kernel.spec.frameworkSound == nil)
    }

    // The worker takes the change and config.json records it; the run keeps its streams (ADR-0144 point 4).
    @Test func aSettingChangeKeepsTheRunsSound() async throws {
        let mac = try await mac()
        let control = FakeMachineControl()
        _ = try await start(mac, control: control)

        _ = try await supervisor.change(.mute(true), of: "mac")
        let info = try await supervisor.change(.microphone(false), of: "mac")

        #expect(control.appliedChanges == [.mute(true), .microphone(false)])
        #expect(info.configuration?.sound == .quiet)
        #expect(try await world.library.machine(named: "mac").sound == .quiet)
        let snapshot = try await supervisor.createSnapshot(of: "mac", named: "after", includingMemory: true)
        #expect(snapshot.frameworkSound == FrameworkSound(plays: true, records: true))
    }

    @Test func aSpecFileMachineOnVirtualizationKeepsItsSpecFilesSound() async throws {
        let spec = VirtualMachineSpec(
            name: "file-mac", cpuCount: 4, memorySize: 8 << 30,
            boot: .macOS(MacOSBoot(hardwareModel: URL(filePath: "/hw"), auxiliaryStorage: URL(filePath: "/aux"))),
            disks: [DiskSpec(image: URL(filePath: "/disk.img"))], display: DisplaySpec(width: 1920, height: 1200),
            sound: .standard)
        let control = FakeMachineControl()
        _ = try await supervisor.start(spec)
        _ = try await supervisor.checkIn(spec.id, worker: 7, control: control)
        try await supervisor.report(.running, detail: nil, for: spec.id)

        let refusal = ServiceError.soundNotOnThisMachine(SoundError.takenFromSpecFile.description)
        await #expect(throws: refusal) { try await supervisor.change(.mute(true), of: "file-mac") }
        await #expect(throws: refusal) { try await supervisor.change(.microphone(true), of: "file-mac") }
        #expect(control.appliedChanges.isEmpty)
    }

    @Test func infoShowsSoundForAMacOSMachineRunningAndStopped() async throws {
        let mac = try await mac(sound: nil)
        #expect(try await supervisor.info(of: "mac").sound == SoundStatus(settings: .quiet))

        _ = try await start(mac)
        #expect(try await supervisor.info(of: "mac").sound?.settings == .quiet)
        try await supervisor.report(.stopped, detail: nil, for: mac.id)

        #expect(try await supervisor.info(of: "mac").sound == SoundStatus(settings: .quiet))
    }

    // A suspended run goes on at its resume with the streams it was saved with.
    @Test func infoShowsTheSuspendedRunsSound() async throws {
        let mac = try await mac(sound: .standard)
        var saved = UpdateWorld.suspension
        saved.frameworkSound = FrameworkSound(plays: true, records: true)
        await world.store.suspend(mac.id, saved)

        let sound = try #require(try await supervisor.info(of: "mac").sound)

        #expect(sound.thisRun == saved.frameworkSound && sound.microphone == .untilStop)
    }

    // A rejoin rebuilds the record from the worker's spec, whose streams and source stay (ADR-0144 points 3 and 8).
    @Test func aRestartedDaemonKeepsTheRunsSound() async throws {
        let mac = try await mac(sound: .quiet)
        var spec = try await world.library.startSpec(for: mac)
        spec.frameworkSound = FrameworkSound(plays: true, records: true, source: false)

        let assignment = try await supervisor.rejoin(
            MachineAssignment(spec: spec), state: .running, worker: 7, control: FakeMachineControl())

        #expect(assignment.spec.frameworkSound == spec.frameworkSound)
        let snapshot = try await supervisor.createSnapshot(of: "mac", named: "rejoined", includingMemory: true)
        #expect(snapshot.frameworkSound == spec.frameworkSound)
    }

    // MARK: - Saved memory (ADR-0144 point 8: another sink or source fails the restore)

    @Test func aResumeKeepsTheSavedRunsSound() async throws {
        let mac = try await mac()
        var saved = UpdateWorld.suspension
        saved.frameworkSound = FrameworkSound(plays: false, records: false, source: false)
        await world.store.suspend(mac.id, saved)

        let assignment = try await start(mac)

        #expect(assignment.spec.savedState == .suspension)
        #expect(assignment.spec.frameworkSound == saved.frameworkSound, "not today's settings")
    }

    // The run's memory, a running machine's or its suspension's; a disk has none.
    @Test func memorySnapshotsKeepTheRunsSound() async throws {
        let control = FakeMachineControl()
        control.savedNetworkPath = .filtered
        _ = try await start(try await mac(), control: control)

        let running = try await supervisor.createSnapshot(of: "mac", named: "running", includingMemory: true)
        #expect(running.frameworkSound == FrameworkSound(plays: true, records: true))
        #expect(running.networkPath == .filtered, "the worker's")

        let stopped = try await mac("stopped")
        var saved = UpdateWorld.suspension
        saved.frameworkSound = FrameworkSound(plays: true, records: false)
        saved.networkPath = .detached
        await world.store.suspend(stopped.id, saved)
        let snapshot = try await supervisor.createSnapshot(of: "stopped", named: "saved", includingMemory: true)
        let disk = try await supervisor.createSnapshot(of: "stopped", named: "disk", includingMemory: false)
        #expect(snapshot.frameworkSound == saved.frameworkSound && disk.frameworkSound == nil)
        #expect(snapshot.networkPath == saved.networkPath && disk.networkPath == nil)
    }

    // Memory whose path the worker does not name is not kept, as no revert could restore it.
    @Test func memoryWithoutItsNetworkPathIsNotSaved() async throws {
        let mac = try await mac()
        let control = FakeMachineControl()
        control.savedNetworkPath = nil
        _ = try await start(mac, control: control)

        await #expect(
            throws: ServiceError.snapshotFailed("the worker did not say which network path the memory has")
        ) {
            try await supervisor.createSnapshot(of: "mac", named: "warm", includingMemory: true)
        }
        #expect(await world.store.stagedSnapshots[mac.id]?.isEmpty ?? true)
        #expect(try await world.library.snapshots(of: mac).isEmpty)
    }

    @Test func aRevertWithMemoryKeepsTheSavedRunsSound() async throws {
        let mac = try await mac()
        let warm = try await memorySnapshot(
            of: mac, sound: FrameworkSound(plays: false, records: false), path: .filtered)

        _ = try await supervisor.revert("mac", to: "warm")
        let assignment = try await checkIn(mac)

        #expect(assignment.spec.savedState != nil)
        #expect(assignment.spec.frameworkSound == warm.frameworkSound)
        #expect(assignment.spec.savedNetworkPath == warm.networkPath)
    }

    // An agent's session holds the machine, so the reverted disk starts, without the Mac's input, and the guest hears
    // why (ADR-0131 point 11).
    @Test func aRevertUnderALeaseToRecordingMemoryStartsFromTheDisk() async throws {
        let mac = try await mac()
        let warm = try await memorySnapshot(of: mac, sound: FrameworkSound(plays: true, records: true))
        _ = try await supervisor.takeControl(of: mac.id, for: holder(), takingSnapshot: false)

        _ = try await supervisor.revert("mac", to: "warm")
        let assignment = try await checkIn(mac)

        #expect(assignment.spec.savedState == nil)
        #expect(assignment.spec.frameworkSound == FrameworkSound(plays: true, records: false))
        let reason = "records the Mac's microphone, which no run does while an agent's session holds the machine"
        #expect(try await supervisor.info(of: "mac").status.detail == "Started from warm's disk: its memory \(reason).")
        #expect(assignment.guestNotice?.revert?.booted == true)
        #expect(try await world.library.machine(named: "mac").guestNotice?.revert?.reason == "it \(reason)")
        #expect(await world.store.reverts.map(\.snapshot) == [warm.id])
        #expect(try await world.library.snapshots(of: mac).first { $0.id == warm.id }?.includesMemory == true)
    }

    // A program in the guest does not bring the Mac's microphone back once the person turned it off (ADR-0131 point
    // 11); with the microphone on, its revert restores the memory.
    @Test func aGuestsRevertToRecordingMemoryNeedsTheMicrophoneOn() async throws {
        let off = try await mac(sound: .quiet)
        let warm = try await memorySnapshot(of: off, sound: FrameworkSound(plays: true, records: true, source: true))

        _ = try await supervisor.revertForGuest(off, to: warm) { _ in }
        let booted = try await checkIn(off)

        #expect(booted.spec.savedState == nil && booted.spec.frameworkSound?.records == false)
        let reason = "records the Mac's microphone, which is off now, and a program's revert does not turn it back on"
        #expect(try await supervisor.info(of: "mac").status.detail == "Started from warm's disk: its memory \(reason).")
        #expect(booted.guestNotice?.revert?.booted == true)
        #expect(try await world.library.machine(named: "mac").guestNotice?.revert?.reason == "it \(reason)")

        let on = try await mac("on")
        let hot = try await memorySnapshot(of: on, sound: FrameworkSound(plays: true, records: true, source: true))
        _ = try await supervisor.revertForGuest(on, to: hot) { _ in }
        let restored = try await checkIn(on, worker: 8)

        #expect(restored.spec.savedState != nil && restored.spec.frameworkSound == hot.frameworkSound)
    }

    // Without a lease the memory restores with its source.
    @Test func aRevertToRecordingMemoryWithoutALeaseRestoresIt() async throws {
        let mac = try await mac(sound: .quiet)
        let warm = try await memorySnapshot(of: mac, sound: FrameworkSound(plays: true, records: true))

        _ = try await supervisor.revert("mac", to: "warm")
        let assignment = try await checkIn(mac)

        #expect(assignment.spec.savedState != nil && assignment.spec.frameworkSound == warm.frameworkSound)
    }
}

// ADR-0144 point 8 for a machine from a spec file, whose suspension is in the place its spec names.
extension VirtualMachineSupervisorTests {
    @Test func aSpecFilesSuspensionResumesWithItsSavedSoundAndTakesNoLease() async throws {
        let suspensions = FakeSuspensionStore()
        let supervisor = makeSupervisor(suspensions: suspensions)
        let place = SuspensionFiles(url: URL(filePath: "/specs/mac-suspended", directoryHint: .isDirectory))
        var spec = VirtualMachineSpec(
            name: "file-mac", cpuCount: 4, memorySize: 8 << 30,
            boot: .macOS(MacOSBoot(hardwareModel: URL(filePath: "/hw"), auxiliaryStorage: URL(filePath: "/aux"))),
            disks: [DiskSpec(image: URL(filePath: "/disk.img"))], display: DisplaySpec(width: 1920, height: 1200),
            sound: .quiet)
        spec.suspension = place.url
        _ = try await supervisor.start(spec)
        _ = try await supervisor.checkIn(spec.id, worker: 4242, control: control)
        try await supervisor.report(.running, detail: nil, for: spec.id)
        var suspension = Self.suspension
        suspension.frameworkSound = FrameworkSound(plays: true, records: true, source: true)
        suspensions.place(place, holds: suspension)
        try await supervisor.report(WorkerReport(.suspended, worker: 4242, suspension: suspension), for: spec.id)
        let session = try #require(processes.owner(4242))
        let holder = LeaseHolder(
            session: .process(session), clientKey: "claude", name: "claude", displayName: "“claude”")

        await #expect(throws: ServiceError.controlRefusedForMicrophone(machine: "file-mac")) {
            try await supervisor.takeControl(of: spec.id, for: holder, takingSnapshot: false)
        }
        spec.savedState = .suspension
        _ = try await supervisor.start(spec)
        let resumed = try await supervisor.checkIn(spec.id, worker: 4242, control: control)

        #expect(resumed.spec.frameworkSound == suspension.frameworkSound, "not the spec file's muted settings")
    }
}
