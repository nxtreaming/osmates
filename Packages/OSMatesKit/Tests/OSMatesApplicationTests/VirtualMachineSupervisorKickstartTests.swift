import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

// Fedora Server's ISO installs in an install worker without a window and with nothing typed on its console: Anaconda
// reads the kickstart, the installed system's first agent answer runs Fedora's end of the first boot, and the guest's
// own stop after `installed` ends the creation (ADR-0173).
extension VirtualMachineSupervisorTests {
    static let fedoraRequest = MachineRequest(
        name: "srv", image: MachineTemplate.fedoraServerISOID, cpuCount: 4, memorySize: 4 << 30, diskSize: 32 << 30)

    func installingFedora(_ supervisor: VirtualMachineSupervisor) async throws
        -> (Task<MachineConfiguration, any Error>, VirtualMachineID, MachineAssignment)
    {
        let creation = Task { try await supervisor.createMachine(Self.fedoraRequest) }
        let id = try await launchedWorker()
        let assignment = try await supervisor.checkIn(id, worker: 9, control: control)
        try await supervisor.report(.running, detail: nil, for: id)
        return (creation, id, assignment)
    }

    func fedoraFirstBootEnds() -> [String] {
        control.guest.journal.filter { $0 == "start /bin/sh -c " + KickstartAnswers.finishScript }
    }

    @Test func installsFedoraServerAndEndsItsFirstBootThroughItsAgent() async throws {
        let supervisor = makeSupervisor()
        let (creation, id, assignment) = try await installingFedora(supervisor)
        let bundle = store.stagingBundle(for: id)

        #expect(assignment.installation != nil && !assignment.opensWindow)
        #expect(assignment.spec.consoleInput == nil, "Anaconda asks nothing")
        #expect(assignment.spec.disks.map(\.image) == [bundle.rootDisk])
        #expect(assignment.spec.discDrives?.map(\.disc) == [bundle.installationMedia, bundle.answerFile])
        #expect(assignment.spec.display == nil, "a headless server, as its cloud image")
        guard case .anaconda(let answers) = await store.installerAnswers[id] else {
            Issue.record("no Anaconda answers")
            return
        }
        #expect(answers.product == .fedoraServer)
        try await eventually { try await installerStep(in: supervisor) == .installingLinux(installer: .fedoraServer) }
        store.setConsole(Self.desktopConsole("progress 80", "progress 90"), of: id)
        try await Task.sleep(for: .seconds(1.2))
        #expect(try await installerStep(in: supervisor) == .installingLinux(installer: .fedoraServer), "no fraction")

        try await supervisor.record(.agentConnected(agent: "osmates-agent 1.0"), for: id)
        try await eventually(every: .milliseconds(5)) { fedoraFirstBootEnds().count == 1 }
        #expect(firstBootEnds().isEmpty, "not Ubuntu's cloud-init wait")
        #expect(try await installerStep(in: supervisor) == .finishing)
        store.appendConsole(Self.desktopConsole("progress 100", "installed"), of: id)
        try await supervisor.report(.stopped, detail: nil, for: id)
        launcher.exit(9)

        let machine = try await creation.value
        #expect(fedoraFirstBootEnds().count == 1, "once")
        #expect(machine.source?.image == MachineTemplate.fedoraServerISOID)
        #expect(await store.configurations[id] == machine)
        #expect(control.powerOffCount == 0 && control.stopCount == 0, "the guest turned itself off")
        #expect(try await events(of: id, in: supervisor).last == .created)
    }

    // Fedora Workstation printed 20 KB of its shutdown after `installed`, past the 16 KiB of the console once read.
    @Test func aFedoraInstallationThatPrintsALongShutdownIsInstalled() async throws {
        let supervisor = makeSupervisor()
        let (creation, id, _) = try await installingFedora(supervisor)
        try await eventually { try await installerStep(in: supervisor) == .installingLinux(installer: .fedoraServer) }
        store.setConsole(Self.desktopConsole("progress 80", "progress 90"), of: id)
        try await supervisor.record(.agentConnected(agent: "osmates-agent 1.0"), for: id)
        try await eventually(every: .milliseconds(5)) { fedoraFirstBootEnds().count == 1 }

        store.appendConsole(Self.desktopConsole("progress 100", "installed") + Self.shutdownLines(4000), of: id)
        try await supervisor.report(.stopped, detail: nil, for: id)
        launcher.exit(9)

        #expect(try await creation.value.source?.image == MachineTemplate.fedoraServerISOID)
    }

    // The %post's failure, or Anaconda's own through its error script, ends the creation with the guest's words.
    @Test func aFedoraInstallationFailsWithTheGuestsWords() async throws {
        let supervisor = makeSupervisor()
        exitsOnPowerOff()
        let (creation, id, _) = try await installingFedora(supervisor)

        store.setConsole(Self.desktopConsole("progress 80", "failed selinux: exit 255"), of: id)

        let failure = ServiceError.installationFailed(
            "Fedora's installation said \(guest: "selinux: exit 255"); the console log has what it printed.")
        await #expect(throws: failure) { try await creation.value }
        #expect(control.powerOffCount == 1, "the worker ends the guest left up")
    }

    @Test func aFedoraGuestThatStopsBeforeItsAgentEndedFails() async throws {
        let supervisor = makeSupervisor()
        let (creation, id, _) = try await installingFedora(supervisor)
        store.setConsole(Self.desktopConsole("progress 90"), of: id)

        try await supervisor.report(.stopped, detail: nil, for: id)
        launcher.exit(9)

        let early = ServiceError.installationFailed(
            "Fedora stopped before its installation finished; the console log says how far.")
        await #expect(throws: early) { try await creation.value }
    }

    // A kickstart that Anaconda did not read leaves its own installer waiting on a screen the worker has not got.
    @Test func aFedoraInstallationHasTheInstallersLimit() async throws {
        let supervisor = makeSupervisor(
            desktopSetUpTimeout: .seconds(60 * 60), installerSetUpTimeout: .milliseconds(300))
        exitsOnPowerOff()
        let (creation, _, _) = try await installingFedora(supervisor)

        await #expect(throws: ServiceError.installationFailed("Fedora was not installed in time.")) {
            try await creation.value
        }
    }
}
