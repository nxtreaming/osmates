import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// One path for settings that change while a machine runs (ADR-0045).
extension VirtualMachineSupervisorTests {
    @Test func appliesAChangeOnTheWorkerFirst() async throws {
        let supervisor = makeSupervisor()
        let machine = try await windowsMachine(supervisor)
        #expect(machine.clipboard == .both)
        try await run(machine, in: supervisor)

        control.settingRefusal = .controlFailed("the worker is busy")
        await #expect(throws: ServiceError.controlFailed("the worker is busy")) {
            _ = try await supervisor.change(.clipboard(.toMac), of: machine.name)
        }
        #expect(try await library.machine(named: machine.name).clipboard == .both, "the record is as it was")

        let info = try await supervisor.change(.clipboard(.toMac), of: machine.name)

        #expect(control.appliedChanges == [.clipboard(.toMac)])
        #expect(try await library.machine(named: machine.name).clipboard == .toMac)
        #expect(info.clipboard?.sharing == .toMac)
    }

    @Test func infoShowsTheClipboard() async throws {
        let supervisor = makeSupervisor()
        let machine = try await windowsMachine(supervisor)
        let stopped = try await supervisor.info(of: machine.name)
        #expect(
            stopped.clipboard == ClipboardStatus(sharing: .both, channel: .unavailable("The machine is not running.")))

        try await run(machine, in: supervisor)
        _ = try await supervisor.change(.clipboard(.toGuest), of: machine.name)
        let running = try await supervisor.info(of: machine.name)

        #expect(running.clipboard == ClipboardStatus(sharing: .toGuest, channel: .ready(user: "dat")))
    }

    // By name or id, without a worker, and recorded for its next start.
    @Test func changesAStoppedMachine() async throws {
        let supervisor = makeSupervisor()
        let machine = try await windowsMachine(supervisor)

        _ = try await supervisor.change(.clipboard(.toMac), of: machine.name)
        let info = try await supervisor.change(.clipboard(.toGuest), of: machine.id.description.uppercased())

        #expect(control.appliedChanges.isEmpty)
        #expect(try await library.machine(named: machine.name).clipboard == .toGuest)
        #expect(
            info.clipboard == ClipboardStatus(sharing: .toGuest, channel: .unavailable("The machine is not running.")))
    }

    // The machine's own setting, not a made-up one, when its worker does not answer.
    @Test func infoKeepsTheSettingWhenTheWorkerDoesNotAnswer() async throws {
        let supervisor = makeSupervisor()
        let machine = try await windowsMachine(supervisor)
        try await run(machine, in: supervisor)
        control.clipboardStatusFailure = .controlFailed("the worker is gone")

        let info = try await supervisor.info(of: machine.name)

        #expect(info.clipboard?.sharing == .both)
        #expect(info.clipboard?.channel == .unavailable(ServiceError.controlFailed("the worker is gone").description))
    }

    @Test func aSpecFileMachineChangesOnlyLive() async throws {
        let supervisor = makeSupervisor()
        var spec = Fixtures.spec(name: "from-a-file")
        spec.guestSystem = .windows
        _ = try await supervisor.start(spec)
        _ = try await supervisor.checkIn(spec.id, worker: 4242, control: control)
        try await supervisor.report(.running, detail: nil, for: spec.id)

        _ = try await supervisor.change(.clipboard(.both), of: "from-a-file")
        #expect(control.appliedChanges == [.clipboard(.both)])
        #expect(try await library.machines().isEmpty)

        try await supervisor.report(.stopped, detail: nil, for: spec.id)
        await #expect(throws: ServiceError.noSuchMachine("from-a-file")) {
            _ = try await supervisor.change(.clipboard(.off), of: "from-a-file")
        }
    }

    // Both ways from its creation, as a Windows machine, and changed on its worker first.
    @Test func linuxSharesTheClipboard() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        #expect(machine.clipboard == .both)
        try await run(machine, in: supervisor)

        let info = try await supervisor.change(.clipboard(.toGuest), of: "dev")

        #expect(control.appliedChanges == [.clipboard(.toGuest)])
        #expect(try await library.machine(named: "dev").clipboard == .toGuest)
        #expect(info.clipboard?.sharing == .toGuest)
    }

    @Test func refusesSharingOnMacOS() async throws {
        let supervisor = makeSupervisor()
        let machine = try await macOSMachine()
        #expect(machine.clipboard == .off)
        try await run(machine, in: supervisor)

        await #expect {
            _ = try await supervisor.change(.clipboard(.both), of: "mac")
        } throws: { error in
            if case .clipboardNotOnThisGuest(let reason) = error as? ServiceError {
                reason == "macOS guests share no clipboard with the Mac yet."
            } else {
                false
            }
        }
        #expect(control.appliedChanges.isEmpty)
    }
}
