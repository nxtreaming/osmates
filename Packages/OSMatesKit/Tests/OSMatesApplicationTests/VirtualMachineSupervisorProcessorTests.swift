import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// ADR-0096: the person renames an engine machine's processor while it is shut down, on the path of ADR-0079, and a
// refused name gives the rule alone.
extension VirtualMachineSupervisorTests {
    @Test func renamesAStoppedMachine() async throws {
        let supervisor = makeSupervisor()
        let machine = try await windowsMachine(supervisor)
        let changes = { [supervisor] in
            try await supervisor.events(after: nil, of: machine.id.description, waiting: .zero)
                .filter { $0.kind == .settingsChanged }.count
        }
        let before = try await changes()

        let info = try await supervisor.change(.processorName("Lab CPU"), of: "win")

        #expect(info.configuration?.processor?.name == "Lab CPU")
        #expect(try await library.machine(named: "win").processor?.name == "Lab CPU")
        #expect(control.appliedChanges.isEmpty, "no worker takes it")
        #expect(try await changes() == before + 1)
    }

    @Test func refusesARenameUnlessStopped() async throws {
        let supervisor = makeSupervisor()
        let machine = try await windowsMachine(supervisor)
        try await run(machine, in: supervisor, worker: 11)

        await #expect(throws: ServiceError.settingNeedsStoppedMachine("win")) {
            _ = try await supervisor.change(.processorName("Lab CPU"), of: "win")
        }
        try await supervisor.report(.paused, detail: nil, for: machine.id)
        await #expect(throws: ServiceError.settingNeedsStoppedMachine("win")) {
            _ = try await supervisor.change(.processorName("Lab CPU"), of: "win")
        }
        #expect(
            ServiceError.settingNeedsStoppedMachine("win").description
                == "win's processors, memory, processor name, network, Rosetta, 3D acceleration and Secure Boot change "
                + "only while it is shut down. Shut it down first.")
        launcher.exit(11)
        try await supervisor.report(.stopped, detail: nil, for: machine.id)

        await store.suspend(machine.id, Self.suspension)
        await #expect(throws: ServiceError.machineSuspended("win")) {
            _ = try await supervisor.change(.processorName("Lab CPU"), of: "win")
        }
        try await store.discardSuspension(of: machine.id)

        _ = try await supervisor.createSnapshot(of: "win", named: "clean", includingMemory: false)
        await store.holdReverts()
        let revert = Task { try await supervisor.revert("win", to: "clean") }
        while await store.heldRevertCount == 0 { await Task.yield() }
        await #expect(throws: ServiceError.machineBeingReverted("win")) {
            _ = try await supervisor.change(.processorName("Lab CPU"), of: "win")
        }
        await store.releaseReverts()
        _ = try await revert.value

        #expect(try await library.machine(named: "win").processor == .standard)
    }

    @Test func refusesARenameOfASpecFileMachine() async throws {
        let supervisor = makeSupervisor()
        var spec = VirtualMachineSpec(
            name: "engine", cpuCount: 2, memorySize: 1 << 30,
            boot: .firmware(
                FirmwareBoot(
                    code: URL(filePath: "/engine/firmware.fd"), variables: URL(filePath: "/engine/nvram.bin"),
                    processor: .standard)),
            guestSystem: .windows)
        spec.id = VirtualMachineID()
        _ = try await supervisor.start(spec)
        _ = try await supervisor.checkIn(spec.id, worker: 7, control: control)
        try await supervisor.report(.running, detail: nil, for: spec.id)

        await #expect(
            throws: ServiceError.invalidSpecification(
                "A machine from a spec file changes only its clipboard, shares, shortcuts, forwards, its network "
                    + "access, its mute, microphone and camera on the OSMates engine, and whether it keeps the Mac "
                    + "awake.")
        ) {
            _ = try await supervisor.change(.processorName("Lab CPU"), of: "engine")
        }
        #expect(control.appliedChanges.isEmpty)
    }

    // The rule alone, without "The virtual machine specification is invalid".
    @Test func refusesARenameOffTheEngine() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)

        await #expect(throws: ServiceError.settingOutOfRange(ProcessorModelError.notOnThisEngine.description)) {
            _ = try await supervisor.change(.processorName("Lab CPU"), of: "dev")
        }
        #expect(
            ServiceError.settingOutOfRange(ProcessorModelError.notOnThisEngine.description).description
                == ProcessorModelError.notOnThisEngine.description)
        #expect(try await library.machine(named: "dev") == machine)
    }

    @Test func refusesAnInvalidName() async throws {
        let supervisor = makeSupervisor()
        _ = try await windowsMachine(supervisor)

        for name in ["", " Lab CPU", String(repeating: "x", count: 65)] {
            await #expect(throws: ServiceError.settingOutOfRange(ProcessorModelError.invalidName(name).description)) {
                _ = try await supervisor.change(.processorName(name), of: "win")
            }
        }
        #expect(try await library.machine(named: "win").processor == .standard)
    }

    // A bundle from before ADR-0096 lists, and says why it does not start, clone, take a setting or a display change.
    @Test func aWindowsConfigurationWithoutAProcessorDoesNotStartCloneOrChange() async throws {
        let supervisor = makeSupervisor()
        var machine = try await windowsMachine(supervisor)
        machine.processor = nil
        try await store.update(machine)
        let launched = launcher.launched.count
        let refusal = ServiceError.invalidSpecification(VirtualMachineSpecError.noProcessor.description)

        #expect(try await supervisor.virtualMachines().contains { $0.name == "win" })
        await #expect(throws: refusal) { _ = try await supervisor.startMachine(named: "win") }
        await #expect(throws: refusal) {
            _ = try await supervisor.clone(CloneRequest(source: "win", name: "win-copy"))
        }
        // The refused start gave it a VM generation (ADR-0064); the changes below write nothing.
        let stored = try await configuration(of: machine)
        await #expect(throws: refusal) { _ = try await supervisor.change(.processorName("Lab CPU"), of: "win") }
        await #expect(throws: refusal) { _ = try await supervisor.change(.cpuCount(2), of: "win") }
        await #expect(throws: refusal) { _ = try await resize(supervisor, to: 2560, 1600) }
        #expect(launcher.launched.count == launched, "no worker launched")
        #expect(try await configuration(of: machine) == stored)
    }

    // A rename recorded while the machine ran is not the processor its memory was saved with.
    @Test func aRunningMachinesSnapshotTakesItsRunsProcessor() async throws {
        let supervisor = makeSupervisor()
        let machine = try await windowsMachine(supervisor)
        try await run(machine, in: supervisor, worker: 11)
        var renamed = try await library.machine(named: "win")
        renamed.processor?.name = "Renamed CPU"
        try await store.update(renamed)

        let snapshot = try await supervisor.createSnapshot(of: "win", named: "warm", includingMemory: true)

        #expect(snapshot.hardware.processor == .standard)
    }

    @Test func clipboardStillChangesLive() async throws {
        let supervisor = makeSupervisor()
        let machine = try await windowsMachine(supervisor)
        try await run(machine, in: supervisor, worker: 11)

        let info = try await supervisor.change(.clipboard(.both), of: "win")

        #expect(info.configuration?.clipboard == .both)
        #expect(control.appliedChanges == [.clipboard(.both)])
    }
}
