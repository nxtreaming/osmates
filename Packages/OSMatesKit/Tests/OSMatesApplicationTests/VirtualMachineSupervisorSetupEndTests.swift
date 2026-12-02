import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

// Only the guest's own stop ends an installation; a stop someone asked for fails the creation (ADR-0072).
extension VirtualMachineSupervisorTests {
    func expectInstallationFailed(
        _ creation: Task<MachineConfiguration, any Error>, id: VirtualMachineID, name: String, reason: String,
        in supervisor: VirtualMachineSupervisor
    ) async throws {
        await #expect(throws: ServiceError.installationFailed(HostText(host: reason))) { try await creation.value }
        #expect(await store.configurations[id] == nil, "the machine did not join the library")
        #expect(try await supervisor.virtualMachines().isEmpty)
        #expect(
            try await state(of: name, in: supervisor)
                == .interrupted(.failed(ServiceError.installationFailed(HostText(host: reason)).explanation)))
        #expect(await store.records[id] != nil, "the creation stays for Resume and Delete")
    }

    @Test(arguments: [false, true])
    func aStopBeforeTheInstallationFinishesFailsTheCreation(installsMacOS: Bool) async throws {
        let supervisor = makeSupervisor()
        let creation: Task<MachineConfiguration, any Error>
        let id: VirtualMachineID
        if installsMacOS {
            creation = Task { try await supervisor.createMachine(Self.macRequest) }
            id = try await launchedWorker()
            _ = try await supervisor.checkIn(id, worker: 9, control: control)
        } else {
            (creation, id) = try await installingWindows(supervisor)
        }

        try await supervisor.stop(id, force: false)
        if installsMacOS {
            // A macOS installation's worker quits without a report (ADR-0063).
            launcher.exit(9)
        } else {
            try await supervisor.report(.stopping, detail: "Pressing the power button.", for: id)
            try await supervisor.report(.stopped, detail: nil, for: id)
            launcher.exit(9)
        }

        #expect(control.stopCount == 1)
        try await expectInstallationFailed(
            creation, id: id, name: installsMacOS ? "mac" : "win",
            reason: installsMacOS
                ? "macOS was stopped before its installation finished." : "Windows was stopped before Setup finished.",
            in: supervisor)
    }

    @Test func aForcedStopBeforeSetupFinishesFailsTheCreation() async throws {
        let supervisor = makeSupervisor()
        let (creation, id) = try await installingWindows(supervisor)
        exitsOnPowerOff()

        try await supervisor.stop(id, force: true)

        #expect(control.powerOffCount == 1)
        try await expectInstallationFailed(
            creation, id: id, name: "win", reason: "Windows was stopped before Setup finished.", in: supervisor)
    }

    // The window's Shut Down or Force Stop, Quit or Force Quit: the worker reports stopping before the stop.
    @Test func aStopTheWorkerWasAskedForFailsTheCreation() async throws {
        let supervisor = makeSupervisor()
        let (creation, id) = try await installingWindows(supervisor)

        try await supervisor.report(.stopping, detail: nil, for: id)
        try await supervisor.report(.stopped, detail: nil, for: id)
        launcher.exit(9)

        #expect(control.stopCount == 0)
        try await expectInstallationFailed(
            creation, id: id, name: "win", reason: "Windows was stopped before Setup finished.", in: supervisor)
    }

    @Test func aStopBeforeSetupStartsFailsTheCreation() async throws {
        let supervisor = makeSupervisor()
        let creation = try createWindows(in: supervisor)
        let id = try await launchedWorker()
        _ = try await supervisor.checkIn(id, worker: 9, control: control)
        try await supervisor.report(.running, detail: nil, for: id)

        try await supervisor.stop(id, force: false)
        try await supervisor.report(.stopping, detail: "Pressing the power button.", for: id)
        try await supervisor.report(
            .stopped, detail: "The guest did not shut down within 30 seconds, so the machine was turned off.", for: id)
        launcher.exit(9)

        try await expectInstallationFailed(
            creation, id: id, name: "win", reason: "Windows was stopped before Setup finished.", in: supervisor)
    }

    // A worker that rejoins a restarted daemon while its machine stops was asked to stop it.
    @Test func anAdoptedInstallationThatRejoinsStoppingFailsWhenItStops() async throws {
        let (id, assignment) = try await installationLeftBehind()
        let restarted = makeSupervisor()
        await restarted.resume()
        _ = try await restarted.rejoin(assignment, state: .stopping, worker: 9, control: control)

        try await restarted.report(.stopped, detail: nil, for: id)
        launcher.exit(9)

        try await eventually {
            try await state(of: "win", in: restarted)
                == .interrupted(
                    .failed(
                        ServiceError.installationFailed("Windows was stopped before Setup finished.").explanation))
        }
        #expect(await store.configurations[id] == nil)
    }

    // A cut nobody asked for, as after a restart loop, fails the creation with the worker's detail.
    @Test func aRestartLoopDuringSetupFailsTheCreationWithItsDetail() async throws {
        let supervisor = makeSupervisor()
        let (creation, id) = try await installingWindows(supervisor)
        let loop =
            "Windows restarted 5 times in a row, each within 3 minutes of starting, so OSMates turned it off. Its "
            + "screen was not read in time."

        try await supervisor.report(.failed, detail: loop, for: id)
        launcher.exit(9)

        try await expectInstallationFailed(creation, id: id, name: "win", reason: loop, in: supervisor)
    }
}
