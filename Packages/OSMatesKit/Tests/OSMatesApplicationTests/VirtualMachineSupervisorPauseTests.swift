import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// What osmatesd does with the clipboard, displays, settings, thumbnails and creations of a paused machine (ADR-0046).
extension VirtualMachineSupervisorTests {
    @Test func refusesClipboardRequestsWhilePaused() async throws {
        let supervisor = makeSupervisor()
        let machine = try await windowsMachine(supervisor)
        try await run(machine, in: supervisor)
        try await supervisor.report(.paused, detail: Self.fullVolume, for: machine.id)
        let paused = ServiceError.machinePaused(machine.id, Self.fullVolume)

        await #expect(throws: paused) { try await supervisor.guest(.clipboardState, in: machine.id) }
        await #expect(throws: paused) {
            try await supervisor.guest(
                .readClipboard(part: .text, sequence: 1, offset: 0, length: 16), in: machine.id)
        }
        await #expect(throws: paused) {
            try await supervisor.guest(
                .stageClipboard(stage: 1, offset: 0, total: 2, data: Data("ok".utf8)), in: machine.id)
        }
        await #expect(throws: paused) {
            try await supervisor.guest(.setClipboard(ClipboardSet(stage: 1)), in: machine.id)
        }
        #expect(control.guest.clipboardSets.isEmpty)
    }

    @Test func refusesAResizeWhilePaused() async throws {
        let supervisor = makeSupervisor()
        let machine = try await windowsMachine(supervisor)
        try await run(machine, in: supervisor)
        try await supervisor.report(.paused, detail: Self.fullVolume, for: machine.id)

        await #expect(throws: ServiceError.machinePaused(machine.id, Self.fullVolume)) {
            try await resize(supervisor, to: 2560, 1600, scale: 2)
        }
        #expect(control.displayResizes.isEmpty)
        #expect(try await library.machine(named: "win").display == machine.display, "nothing is recorded")
    }

    // The worker takes clipboard and share changes at once; the guest sees the shares once it runs.
    @Test func appliesSettingChangesWhilePaused() async throws {
        let supervisor = makeSupervisor()
        let machine = try await windowsMachine(supervisor)
        try await run(machine, in: supervisor)
        try await supervisor.report(.paused, detail: Self.fullVolume, for: machine.id)

        _ = try await supervisor.change(.share(Self.work), of: machine.name)
        let info = try await supervisor.change(.clipboard(.off), of: machine.name)

        #expect(control.appliedChanges == [.share(Self.work), .clipboard(.off)])
        #expect(try await library.machine(named: machine.name).shares == [Self.work])
        #expect(info.status.state == .paused && info.configuration?.clipboard == .off)
    }

    // Its screen stands still while it is paused, and still shows.
    @Test func thumbnailsPausedMachines() async throws {
        let supervisor = makeSupervisor(thumbnailReuse: .zero)
        let machine = try await runningMachineWithADisplay(supervisor)
        try await supervisor.report(.paused, detail: Self.fullVolume, for: machine.id)

        let thumbnail = try #require(try await supervisor.thumbnail(of: machine.id))

        #expect(thumbnail.png == FakeMachineControl.png)
        #expect(control.screenshotSizes == [MachineThumbnail.maximumPixelSize])
        try await supervisor.stop(machine.id)
        #expect(await store.thumbnailWrites == 2, "the last is written before it stops")
    }

    // The install worker's pause shows in its creation, and goes once there is room.
    @Test func showsAPausedInstallationInItsCreation() async throws {
        let supervisor = makeSupervisor()
        let creation = try createWindows(in: supervisor)
        let id = try await launchedWorker()
        _ = try await supervisor.checkIn(id, worker: 9, control: control)
        try await supervisor.report(.running, detail: nil, for: id)
        try await until {
            try await state(of: "win", in: supervisor) == .inProgress(step: .installingWindows, job: nil)
        }

        try await supervisor.report(.paused, detail: Self.fullVolume, for: id)

        let paused = try #require(try await supervisor.library().creations.first)
        #expect(paused.pauseReason == Self.fullVolume)
        #expect(paused.state == .inProgress(step: .installingWindows, job: nil))
        #expect(try await supervisor.thumbnail(of: id)?.png == FakeMachineControl.png, "its screen still shows")
        try await supervisor.report(.running, detail: nil, for: id)
        #expect(try await supervisor.library().creations.first?.pauseReason == nil)
        creation.cancel()
        _ = try? await creation.value
    }

    // Setup that waits for room longer than the installation may take still finishes: the wait does not count.
    @Test func finishesAnInstallationPausedPastItsTimeLimit() async throws {
        let supervisor = makeSupervisor(installTimeout: .seconds(1))
        let creation = try createWindows(in: supervisor)
        let id = try await launchedWorker()
        _ = try await supervisor.checkIn(id, worker: 9, control: control)
        try await supervisor.report(.running, detail: nil, for: id)
        store.setConsole("BdsDxe: starting Boot0001 \"UEFI OSMates OSMates DVD-ROM Drive 0123456789AB\"\r\n", of: id)
        try await until { control.performed.count == 5 }
        try await supervisor.report(.paused, detail: Self.fullVolume, for: id)

        try await Task.sleep(for: .milliseconds(1500))
        try await supervisor.report(.running, detail: nil, for: id)
        try await supervisor.report(.stopped, detail: nil, for: id)

        let machine = try await creation.value
        #expect(await store.configurations[machine.id] == machine)
        #expect(launcher.terminated.isEmpty)
    }
}
