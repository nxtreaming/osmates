import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// ADR-0079: Virtualization.framework does not load the saved memory of a Linux guest that left its USB controller
// without a driver, so such memory is refused before anything is saved.
extension VirtualMachineRunnerTests {
    static let undriven = GuestUSBController(address: "0000:00:0b.0")

    @Test func refusesMemoryOfAGuestWithoutAUSBDriverBeforeSaving() async throws {
        engine.memorySaving = .whileGuestDrivesUSB
        let (runner, machine, run, _) = try await runningMachine(before: { $0.usbControllersAnswer = [Self.undriven] })
        try await agentAnswers(runner)

        await #expect(
            throws: ServiceError.memoryNotSaved(
                spec.name, reason: "\(SavedMemoryRefusal.controllersWithoutDriver(["0000:00:0b.0"]))")
        ) {
            try await runner.snapshot(into: Self.snapshotFolder, includingMemory: true).isWhole
        }
        #expect(machine.snapshots.isEmpty)
        #expect(!machine.guest.answered.contains("disk/flush"), "nothing was held or flushed")

        #expect(try await runner.snapshot(into: Self.snapshotFolder, includingMemory: false).isWhole)
        #expect(machine.snapshots.map(\.includingMemory) == [false])
        machine.finish(with: .stopped)
        await run.value
    }

    // The guest is asked at the save, not only when its agent connected: a driver can come and go.
    @Test func savesMemoryOnceTheGuestDrivesItsUSBController() async throws {
        engine.memorySaving = .whileGuestDrivesUSB
        let (runner, machine, run, _) = try await runningMachine(before: { $0.usbControllersAnswer = [Self.undriven] })
        try await agentAnswers(runner)
        try await eventually { await runner.usbControllers == [Self.undriven] }

        machine.guest.usbControllersAnswer = [GuestUSBController(address: "0000:00:0b.0", driver: "xhci_hcd")]
        #expect(try await runner.snapshot(into: Self.snapshotFolder, includingMemory: true).isWhole)

        #expect(machine.snapshots.map(\.includingMemory) == [true])
        let answered = machine.guest.answered
        let asked = try #require(answered.lastIndex(of: "usb/controllers"))
        #expect(answered[asked...].contains("disk/flush"), "the flush follows the question")
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func refusesMemoryWhileTheAgentHasNotNamedItsUSBControllers() async throws {
        engine.memorySaving = .whileGuestDrivesUSB
        let (runner, machine, run, _) = try await runningMachine(before: {
            $0.usbControllersFailure = .guestRequestFailed("cannot read the PCI devices")
        })
        try await agentAnswers(runner)

        await #expect(
            throws: ServiceError.memoryNotSaved(spec.name, reason: "\(SavedMemoryRefusal.notToldByAgent)")
        ) {
            try await runner.snapshot(into: Self.snapshotFolder, includingMemory: true).isWhole
        }
        machine.guest.usbControllersFailure = nil
        machine.guest.usbControllersAnswer = []
        await #expect(
            throws: ServiceError.memoryNotSaved(spec.name, reason: "\(SavedMemoryRefusal.noControllerSeen)")
        ) {
            try await runner.snapshot(into: Self.snapshotFolder, includingMemory: true).isWhole
        }
        #expect(machine.snapshots.isEmpty)
        machine.finish(with: .stopped)
        await run.value
    }

    // A guest the person paused cannot answer; what its agent named when it connected stands.
    @Test func savesAPausedGuestsMemoryOnWhatItsAgentNamed() async throws {
        engine.memorySaving = .whileGuestDrivesUSB
        let (runner, machine, run, _) = try await runningMachine()
        try await agentAnswers(runner)
        try await eventually { await runner.usbControllers != nil }
        try await runner.pause()
        let asked = machine.guest.answered.filter { $0 == "usb/controllers" }.count

        #expect(try await runner.snapshot(into: Self.snapshotFolder, includingMemory: true).isWhole)

        #expect(machine.snapshots.map(\.includingMemory) == [true])
        #expect(machine.guest.answered.filter { $0 == "usb/controllers" }.count == asked)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func refusesAPausedGuestsMemoryOnWhatItsAgentNamed() async throws {
        engine.memorySaving = .whileGuestDrivesUSB
        let (runner, machine, run, _) = try await runningMachine(before: { $0.usbControllersAnswer = [Self.undriven] })
        try await agentAnswers(runner)
        try await eventually { await runner.usbControllers == [Self.undriven] }
        try await runner.pause()
        machine.guest.usbControllersAnswer = [GuestUSBController(address: "0000:00:0b.0", driver: "xhci_hcd")]
        let asked = machine.guest.answered.filter { $0 == "usb/controllers" }.count

        await #expect(
            throws: ServiceError.memoryNotSaved(
                spec.name, reason: "\(SavedMemoryRefusal.controllersWithoutDriver(["0000:00:0b.0"]))")
        ) {
            try await runner.snapshot(into: Self.snapshotFolder, includingMemory: true).isWhole
        }
        #expect(machine.snapshots.isEmpty)
        #expect(machine.guest.answered.filter { $0 == "usb/controllers" }.count == asked)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func refusesAPausedGuestsMemoryWhenItsAgentNamedNothing() async throws {
        engine.memorySaving = .whileGuestDrivesUSB
        let (runner, machine, run, _) = try await runningMachine(before: {
            $0.usbControllersFailure = .guestRequestFailed("cannot read the PCI devices")
        })
        try await agentAnswers(runner)
        try await eventually { machine.guest.answered.contains("usb/controllers") }
        try await runner.pause()
        let asked = machine.guest.answered.filter { $0 == "usb/controllers" }.count

        await #expect(
            throws: ServiceError.memoryNotSaved(spec.name, reason: "\(SavedMemoryRefusal.notToldByAgent)")
        ) {
            try await runner.snapshot(into: Self.snapshotFolder, includingMemory: true).isWhole
        }
        #expect(machine.snapshots.isEmpty)
        #expect(machine.guest.answered.filter { $0 == "usb/controllers" }.count == asked)
        machine.finish(with: .stopped)
        await run.value
    }

    // The guest's grace has started while it answered, and a hold would take from it.
    @Test func refusesAMemorySnapshotWhenTheShutdownStartsWhileTheGuestIsAsked() async throws {
        engine.memorySaving = .whileGuestDrivesUSB
        let (runner, machine, run, _) = try await runningMachine(heartbeatTimeout: .seconds(10))
        try await agentAnswers(runner)
        try await eventually { await runner.usbControllers != nil }
        machine.guest.powerOffOutcome = .ignored
        machine.guest.holdsUSBControllers = true
        let asked = machine.guest.answered.filter { $0 == "usb/controllers" }.count
        let snapshot = Task { try await runner.snapshot(into: Self.snapshotFolder, includingMemory: true).isWhole }
        try await eventually { machine.guest.answered.filter { $0 == "usb/controllers" }.count > asked }

        let shutDown = Task { await runner.shutDown(timeout: .milliseconds(500)) }
        try await eventually { machine.guest.powerOffs == 1 }
        machine.guest.holdsUSBControllers = false

        await #expect(throws: ServiceError.workerNotReady(spec.name)) { try await snapshot.value }
        #expect(machine.snapshots.isEmpty)
        await shutDown.value
        await run.value
    }
}
