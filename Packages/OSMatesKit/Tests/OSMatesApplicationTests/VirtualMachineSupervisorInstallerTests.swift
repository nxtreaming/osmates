import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

// Omarchy's ISO installs in an install worker without a window; the console sign-in runs the set-up, whose lines say
// how far it is, and the guest's own stop ends the creation (ADR-0156).
extension VirtualMachineSupervisorTests {
    static let omarchyRequest = MachineRequest(
        name: "arch", image: "omarchy", cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
        display: DisplaySpec(width: 1920, height: 1080), password: "arch-secret")

    func installingOmarchy(_ supervisor: VirtualMachineSupervisor) async throws
        -> (Task<MachineConfiguration, any Error>, VirtualMachineID, MachineAssignment)
    {
        let creation = Task { try await supervisor.createMachine(Self.omarchyRequest) }
        let id = try await launchedWorker()
        let assignment = try await supervisor.checkIn(id, worker: 9, control: control)
        try await supervisor.report(.running, detail: nil, for: id)
        return (creation, id, assignment)
    }

    func omarchyStep(in supervisor: VirtualMachineSupervisor) async throws -> CreationStep? {
        guard case .inProgress(let step, _) = try await state(of: "arch", in: supervisor) else { return nil }
        return step
    }

    @Test func installsOmarchyInAnInstallWorker() async throws {
        let supervisor = makeSupervisor()
        let (creation, id, assignment) = try await installingOmarchy(supervisor)
        let bundle = store.stagingBundle(for: id)

        #expect(assignment.installation != nil && !assignment.opensWindow)
        #expect(assignment.spec.signIn?.prompt == "arch login:")
        #expect(assignment.spec.disks.map(\.image) == [bundle.rootDisk])
        #expect(assignment.spec.discDrives?.map(\.disc) == [bundle.installationMedia, bundle.answerFile])
        #expect(assignment.spec.discDrives?.allSatisfy(\.required) == true)
        #expect(assignment.spec.display == DisplaySpec(width: 1920, height: 1080))
        #expect(
            assignment.ownDiscs.contains(bundle.installationMedia) && assignment.ownDiscs.contains(bundle.answerFile))
        guard case .omarchy(let answers) = await store.installerAnswers[id] else {
            Issue.record("no Omarchy answers")
            return
        }
        #expect(answers.hostname == "arch")
        try await eventually { try await omarchyStep(in: supervisor) == .installingLinux(installer: .omarchy) }
        store.setConsole("omarchy-n1x-rescue login: ", of: id)
        try await Task.sleep(for: .seconds(1.2))
        #expect(try await omarchyStep(in: supervisor) == .installingLinux(installer: .omarchy), "the installer's run")
        store.appendConsole("\r\narch login: root\r\nPassword: \r\n" + Self.desktopConsole("progress 50"), of: id)
        try await eventually { try await omarchyStep(in: supervisor) == .installingDesktop(fraction: 0.5) }
        store.appendConsole(Self.desktopConsole("progress 100", "installed"), of: id)
        try await supervisor.report(.stopped, detail: nil, for: id)
        try await eventually { try await omarchyStep(in: supervisor) == .finishing }
        launcher.exit(9)

        let machine = try await creation.value
        #expect(machine.source?.image == "omarchy")
        #expect(await store.configurations[id] == machine)
        #expect(await store.staged.isEmpty)
        #expect(control.powerOffCount == 0 && control.stopCount == 0, "the guest turned itself off")
        #expect(try await events(of: id, in: supervisor).last == .created)
    }

    @Test func anOmarchySetUpFailsWithTheGuestsWords() async throws {
        let supervisor = makeSupervisor()
        exitsOnPowerOff()
        let (creation, id, _) = try await installingOmarchy(supervisor)

        store.setConsole(Self.desktopConsole("progress 50", "failed session: exit 1"), of: id)

        let failure = Self.desktopFailure("session: exit 1")
        await #expect(throws: failure) { try await creation.value }
        #expect(control.powerOffCount == 1, "the worker ends the guest left up")
        #expect(try await state(of: "arch", in: supervisor) == .interrupted(.failed(failure.explanation)))
        #expect(await store.records[id] != nil, "Resume and Delete stay")
    }

    // The installer reboots by itself; only the set-up's own stop after `installed` counts.
    @Test func anOmarchyGuestThatStopsBeforeItsSetUpFails() async throws {
        let supervisor = makeSupervisor()
        let (creation, id, _) = try await installingOmarchy(supervisor)
        store.setConsole("omarchy-n1x-rescue login: ", of: id)

        try await supervisor.report(.stopped, detail: nil, for: id)
        launcher.exit(9)

        await #expect(throws: Self.desktopStoppedEarly) { try await creation.value }
    }

    @Test func anOmarchyInstallationHasItsOwnLimit() async throws {
        let supervisor = makeSupervisor(
            desktopSetUpTimeout: .seconds(60 * 60), installerSetUpTimeout: .milliseconds(300))
        exitsOnPowerOff()
        let (creation, _, _) = try await installingOmarchy(supervisor)

        await #expect(throws: ServiceError.installationFailed("The desktop was not installed in time.")) {
            try await creation.value
        }
    }

    @Test func cancellingAnOmarchyInstallationEndsTheWorkerFirst() async throws {
        let supervisor = makeSupervisor()
        let (creation, _, _) = try await installingOmarchy(supervisor)
        exitsOnPowerOff()
        let ranAtDiscard = Seen()
        await store.onDiscard { [launcher] _ in ranAtDiscard.see(launcher.isRunning(9)) }

        creation.cancel()

        await #expect(throws: CancellationError.self) { try await creation.value }
        #expect(control.powerOffCount == 1)
        #expect(ranAtDiscard.wasSeen == false, "the staged files went after the worker")
        #expect(await store.staged.isEmpty)
        #expect(try await supervisor.creations().isEmpty)
    }

    @Test func resumeInstallsOmarchyAgainWithANewSignIn() async throws {
        let supervisor = makeSupervisor()
        exitsOnPowerOff()
        let (creation, id, first) = try await installingOmarchy(supervisor)
        store.setConsole(Self.desktopConsole("failed agent: exit 1"), of: id)
        _ = try? await creation.value
        store.setConsole("", of: id)
        launcher.nextWorker = 10

        let resumed = Task { try await supervisor.resumeCreation(named: "arch") }
        try await eventually(every: .milliseconds(5)) { launcher.launched.count == 2 }
        let assignment = try await supervisor.checkIn(id, worker: 10, control: control)
        try await supervisor.report(.running, detail: nil, for: id)
        #expect(await store.restaged == [id])
        #expect(assignment.spec.signIn?.password != first.spec.signIn?.password)
        store.setConsole(Self.desktopConsole("progress 100", "installed"), of: id)
        try await supervisor.report(.stopped, detail: nil, for: id)
        launcher.exit(10)

        #expect(try await resumed.value.source?.image == "omarchy")
    }

    // A daemon that restarts during the installation adopts its worker with the installer's limit and checks.
    @Test func anAdoptedOmarchyInstallationKeepsItsChecks() async throws {
        let gone = FakeWorkerLauncher()
        let first = makeSupervisor(workerExit: .milliseconds(10), launcher: gone)
        let creation = Task { try await first.createMachine(Self.omarchyRequest) }
        let id = try await launchedWorker(by: gone)
        let assignment = try await first.checkIn(id, worker: 9, control: control)
        try await first.report(.running, detail: nil, for: id)
        let record = try #require(await store.records[id])
        let staged = try #require(await store.staged[id])
        creation.cancel()
        _ = try? await creation.value
        await store.record(record)
        _ = try await store.stage(staged)

        let restarted = makeSupervisor(rejoinGrace: .seconds(10), installerSetUpTimeout: .milliseconds(300))
        await restarted.resume()
        exitsOnPowerOff()
        _ = try await restarted.rejoin(assignment, state: .running, worker: 9, control: control)

        #expect(try await omarchyStep(in: restarted) == .installingLinux(installer: .omarchy))
        let late = Self.desktopLate.explanation
        try await eventually { try await state(of: "arch", in: restarted) == .interrupted(.failed(late)) }
    }

    static let desktopLate = ServiceError.installationFailed("The desktop was not installed in time.")

    // A clone of an Omarchy machine, which has no cloud-init: its agent's first answer sets its host name, once.
    func cloneLeftToNameItsGuest(_ supervisor: VirtualMachineSupervisor) async throws -> MachineConfiguration {
        var machine = try await libraryMachine(supervisor, name: "arch-2")
        machine.guestHostName = "arch-2"
        try await store.update(machine)
        try await run(machine, in: supervisor)
        return machine
    }

    func hostNameStarts() -> [String] {
        control.guest.journal.filter { $0.hasPrefix("start /usr/bin/hostnamectl") }
    }

    @Test func aClonesAgentSetsItsGuestsHostNameOnce() async throws {
        let supervisor = makeSupervisor()
        let machine = try await cloneLeftToNameItsGuest(supervisor)

        try await supervisor.record(.agentConnected(agent: "osmates-agent 1.0"), for: machine.id)
        try await eventually { try await library.machine(named: "arch-2").guestHostName == nil }
        #expect(hostNameStarts() == ["start /usr/bin/hostnamectl set-hostname arch-2"])

        try await supervisor.record(.agentConnected(agent: "osmates-agent 1.0"), for: machine.id)
        try await Task.sleep(for: .milliseconds(100))
        #expect(hostNameStarts().count == 1, "the guest has it")
    }

    @Test func aGuestThatDidNotTakeItsHostNameIsAskedAtTheNextAnswer() async throws {
        let supervisor = makeSupervisor()
        let machine = try await cloneLeftToNameItsGuest(supervisor)
        control.guest.refuseToStart("/usr/bin/hostnamectl", because: "Could not set the host name.")

        try await eventually {
            try await supervisor.record(.agentConnected(agent: "osmates-agent 1.0"), for: machine.id)
            return hostNameStarts().count >= 2
        }
        #expect(try await library.machine(named: "arch-2").guestHostName == "arch-2", "asked again later")
    }
}
