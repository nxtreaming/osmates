import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

// Ubuntu Server's ISO installs in an install worker without a window: the console answers the installer's question,
// the installed system's first agent answer ends its first boot through the agent, and the guest's own stop after
// `installed` ends the creation (ADR-0173).
extension VirtualMachineSupervisorTests {
    static let ubuntuRequest = MachineRequest(
        name: "srv", image: MachineTemplate.ubuntuServerISOID, cpuCount: 4, memorySize: 4 << 30, diskSize: 32 << 30)

    func installingUbuntu(_ supervisor: VirtualMachineSupervisor) async throws
        -> (Task<MachineConfiguration, any Error>, VirtualMachineID, MachineAssignment)
    {
        let creation = Task { try await supervisor.createMachine(Self.ubuntuRequest) }
        let id = try await launchedWorker()
        let assignment = try await supervisor.checkIn(id, worker: 9, control: control)
        try await supervisor.report(.running, detail: nil, for: id)
        return (creation, id, assignment)
    }

    func installerStep(in supervisor: VirtualMachineSupervisor) async throws -> CreationStep? {
        guard case .inProgress(let step, _) = try await state(of: "srv", in: supervisor) else { return nil }
        return step
    }

    func firstBootEnds() -> [String] {
        control.guest.journal.filter { $0 == "start /bin/sh -c " + AutoinstallAnswers.finishScript }
    }

    static func ubuntuFailure(_ words: String) -> ServiceError {
        .installationFailed("Ubuntu's installation said \(guest: words); the console log has what it printed.")
    }

    @Test func installsUbuntuServerAndEndsItsFirstBootThroughItsAgent() async throws {
        let supervisor = makeSupervisor()
        let (creation, id, assignment) = try await installingUbuntu(supervisor)
        let bundle = store.stagingBundle(for: id)

        #expect(assignment.installation != nil && !assignment.opensWindow)
        #expect(assignment.spec.consoleInput == .answer(AutoinstallAnswers.confirmation))
        #expect(assignment.spec.disks.map(\.image) == [bundle.rootDisk])
        #expect(assignment.spec.discDrives?.map(\.disc) == [bundle.installationMedia, bundle.answerFile])
        #expect(assignment.spec.display == nil, "a headless server, as its cloud image")
        guard case .subiquity = await store.installerAnswers[id] else {
            Issue.record("no Subiquity answers")
            return
        }
        try await eventually { try await installerStep(in: supervisor) == .installingLinux(installer: .ubuntuServer) }
        store.setConsole(Self.desktopConsole("progress 80", "progress 90"), of: id)
        try await Task.sleep(for: .seconds(1.2))
        #expect(try await installerStep(in: supervisor) == .installingLinux(installer: .ubuntuServer), "no fraction")
        #expect(firstBootEnds().isEmpty, "the live system has no agent")

        try await supervisor.record(.agentConnected(agent: "osmates-agent 1.0"), for: id)
        try await eventually(every: .milliseconds(5)) { firstBootEnds().count == 1 }
        #expect(try await installerStep(in: supervisor) == .finishing)
        try await supervisor.record(.agentConnected(agent: "osmates-agent 1.0"), for: id)
        store.appendConsole(Self.desktopConsole("progress 100", "installed"), of: id)
        try await supervisor.report(.stopped, detail: nil, for: id)
        launcher.exit(9)

        let machine = try await creation.value
        #expect(firstBootEnds().count == 1, "once")
        #expect(machine.source?.image == MachineTemplate.ubuntuServerISOID)
        #expect(await store.configurations[id] == machine)
        #expect(await store.staged.isEmpty)
        #expect(control.powerOffCount == 0 && control.stopCount == 0, "the guest turned itself off")
        #expect(try await events(of: id, in: supervisor).last == .created)
    }

    // The late command's failure, or the installer's own through its error command, ends the creation at once.
    @Test func anUbuntuInstallationFailsWithTheGuestsWords() async throws {
        let supervisor = makeSupervisor()
        exitsOnPowerOff()
        let (creation, id, _) = try await installingUbuntu(supervisor)

        store.setConsole(Self.desktopConsole("progress 80", "failed agent: exit 1"), of: id)

        let failure = Self.ubuntuFailure("agent: exit 1")
        await #expect(throws: failure) { try await creation.value }
        #expect(control.powerOffCount == 1, "the worker ends the guest left up")
        #expect(try await state(of: "srv", in: supervisor) == .interrupted(.failed(failure.explanation)))
    }

    // The installer reboots into the installed system; a stop before the agent's `installed` is no installation.
    @Test func anUbuntuGuestThatStopsBeforeItsAgentEndedFails() async throws {
        let supervisor = makeSupervisor()
        let (creation, id, _) = try await installingUbuntu(supervisor)
        store.setConsole(Self.desktopConsole("progress 90"), of: id)

        try await supervisor.report(.stopped, detail: nil, for: id)
        launcher.exit(9)

        let early = ServiceError.installationFailed(
            "Ubuntu stopped before its installation finished; the console log says how far.")
        await #expect(throws: early) { try await creation.value }
    }

    @Test func anUbuntuInstallationHasTheInstallersLimit() async throws {
        let supervisor = makeSupervisor(
            desktopSetUpTimeout: .seconds(60 * 60), installerSetUpTimeout: .milliseconds(300))
        exitsOnPowerOff()
        let (creation, _, _) = try await installingUbuntu(supervisor)

        await #expect(throws: ServiceError.installationFailed("Ubuntu was not installed in time.")) {
            try await creation.value
        }
    }

    // An agent that answered before osmatesd restarted is not announced again: the adoption asks the worker.
    @Test func anAdoptedUbuntuInstallationEndsTheFirstBootOfAnAgentThatAnswered() async throws {
        let gone = FakeWorkerLauncher()
        let first = makeSupervisor(workerExit: .milliseconds(10), launcher: gone)
        let creation = Task { try await first.createMachine(Self.ubuntuRequest) }
        let id = try await launchedWorker(by: gone)
        let assignment = try await first.checkIn(id, worker: 9, control: control)
        try await first.report(.running, detail: nil, for: id)
        let record = try #require(await store.records[id])
        let staged = try #require(await store.staged[id])
        creation.cancel()
        _ = try? await creation.value
        await store.record(record)
        _ = try await store.stage(staged)
        control.reportedAgentStatus = GuestAgentStatus(
            identity: GuestAgentIdentity(
                version: "1.0", build: FakeGuestAgent.build(0xAA), system: .linux, architecture: "aarch64"))

        let restarted = makeSupervisor(rejoinGrace: .seconds(10), installerSetUpTimeout: .seconds(5))
        await restarted.resume()
        exitsOnPowerOff()
        _ = try await restarted.rejoin(assignment, state: .running, worker: 9, control: control)

        try await eventually(every: .milliseconds(5)) { firstBootEnds().count == 1 }
        #expect(try await installerStep(in: restarted) == .finishing)
        // The guest says nothing more, so the adopted installation keeps the installer's limit.
        let late = ServiceError.installationFailed("Ubuntu was not installed in time.").explanation
        try await eventually(timeout: .seconds(30)) {
            try await state(of: "srv", in: restarted) == .interrupted(.failed(late))
        }
    }
}
