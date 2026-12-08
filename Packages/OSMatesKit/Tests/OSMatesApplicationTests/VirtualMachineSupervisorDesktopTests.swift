import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

// A desktop's set-up boots the staged machine once in an install worker without a window, and its console says how
// far it is (ADR-0136).
extension VirtualMachineSupervisorTests {
    static let desktopRequest = MachineRequest(
        name: "desk", image: "debian-13-desktop", cpuCount: 4, memorySize: 4 << 30, diskSize: 32 << 30,
        display: DisplaySpec(width: 1280, height: 800), password: "desk-secret")

    static func desktopConsole(_ lines: String...) -> String {
        "[    3.100] systemd[1]: Started cloud-final.service.\r\n"
            + lines.map { "\(LinuxDesktop.consolePrefix)\($0)\r\nSetting up xfce4 ...\r\n" }.joined()
    }

    static func desktopFailure(_ words: String) -> ServiceError {
        .installationFailed("The desktop's set-up said \(guest: words); the console log has what it printed.")
    }

    static let desktopStoppedEarly = ServiceError.installationFailed(
        "The desktop's set-up stopped before it finished; the console log has what it printed.")

    static func turnedOff(after grace: String) -> VirtualMachineEvent.Kind {
        .state(
            .running,
            detail: "The guest did not turn itself off within \(grace) of saying it was installed, so osmatesd turns "
                + "it off.")
    }

    // systemd's lines as a guest powers off, `count` of them: Fedora Workstation printed 20 KB after `installed`.
    static func shutdownLines(_ count: Int) -> String {
        String(
            repeating:
                "[\u{1B}[0;32m  OK  \u{1B}[0m] Stopped \u{1B}[0;1;39muser@1000.service\u{1B}[0m - User Manager.\r\n",
            count: count)
    }

    func installingDesktop(_ supervisor: VirtualMachineSupervisor) async throws
        -> (Task<MachineConfiguration, any Error>, VirtualMachineID, MachineAssignment)
    {
        let creation = Task { try await supervisor.createMachine(Self.desktopRequest) }
        let id = try await launchedWorker()
        let assignment = try await supervisor.checkIn(id, worker: 9, control: control)
        try await supervisor.report(.running, detail: nil, for: id)
        return (creation, id, assignment)
    }

    func desktopStep(in supervisor: VirtualMachineSupervisor) async throws -> CreationStep? {
        guard case .inProgress(let step, _) = try await state(of: "desk", in: supervisor) else { return nil }
        return step
    }

    @Test func createsADesktopInAnInstallWorker() async throws {
        let supervisor = makeSupervisor()
        let (creation, id, assignment) = try await installingDesktop(supervisor)

        #expect(assignment.installation != nil && !assignment.opensWindow)
        #expect(assignment.spec.network != nil, "the set-up downloads its packages")
        #expect(assignment.spec.display == DisplaySpec(width: 1280, height: 800))
        #expect(await store.records[id]?.phase == .install)
        #expect(await store.seeds[id]?.desktop == .xfce)
        try await eventually { try await desktopStep(in: supervisor) == .installingDesktop(fraction: nil) }
        store.setConsole(Self.desktopConsole("progress 10"), of: id)
        try await eventually { try await desktopStep(in: supervisor) == .installingDesktop(fraction: 0.1) }
        store.setConsole(Self.desktopConsole("progress 10", "progress 60"), of: id)
        try await eventually { try await desktopStep(in: supervisor) == .installingDesktop(fraction: 0.6) }
        store.setConsole(Self.desktopConsole("progress 10", "progress 60", "progress 100", "installed"), of: id)
        try await supervisor.report(.stopped, detail: nil, for: id)
        try await eventually { try await desktopStep(in: supervisor) == .finishing }
        launcher.exit(9)

        let machine = try await creation.value
        #expect(machine.source?.image == "debian-13-desktop")
        #expect(machine.display == DisplaySpec(width: 1280, height: 800))
        #expect(await store.configurations[id] == machine)
        #expect(await store.staged.isEmpty)
        #expect(control.powerOffCount == 0 && control.stopCount == 0, "the guest turned itself off")
        #expect(try await events(of: id, in: supervisor).last == .created)
        let offsets = store.consoleReads.compactMap(\.offset)
        #expect(offsets.count == store.consoleReads.count, "every read goes on from the last")
        #expect(store.consoleReads.allSatisfy { $0.limit == 64 << 10 })
        #expect(offsets == offsets.sorted(), "no byte is read twice")
    }

    // The set-up boot runs the desktop's kernel, so the pages its 3D driver needs hold from the machine's first start
    // (ADR-0193 point 7).
    @Test func theSetUpBootRecordsThePagesTheDesktopsDriverNeeds() async throws {
        let supervisor = makeSupervisor()
        let (creation, id, assignment) = try await installingDesktop(supervisor)
        #expect(assignment.spec.fourKiBPages == nil)

        try await supervisor.record(.gpuPages(fourKiB: true), for: id)
        store.setConsole(Self.desktopConsole("progress 100", "installed"), of: id)
        try await supervisor.report(.stopped, detail: nil, for: id)
        launcher.exit(9)

        let machine = try await creation.value
        #expect(machine.fourKiBPages == true)
        #expect(await store.configurations[id]?.fourKiBPages == true)
    }

    @Test func installedCountsHoweverMuchTheGuestPrintsAfterIt() async throws {
        let supervisor = makeSupervisor()
        let (creation, id, _) = try await installingDesktop(supervisor)
        store.setConsole(Self.desktopConsole("progress 10"), of: id)
        try await eventually { try await desktopStep(in: supervisor) == .installingDesktop(fraction: 0.1) }

        store.appendConsole(Self.desktopConsole("progress 100", "installed") + Self.shutdownLines(4000), of: id)
        try await supervisor.report(.stopped, detail: nil, for: id)
        launcher.exit(9)

        #expect(try await creation.value.source?.image == "debian-13-desktop")
        let reads = store.consoleReads.filter { $0.machine == id }
        #expect(reads.count > 4, "a piece at a time: \(reads.count) reads")
    }

    // The wait for the stop looks four times a second; the console is read at most once a second.
    @Test func readsTheConsoleAtMostOnceASecond() async throws {
        let supervisor = makeSupervisor()
        exitsOnPowerOff()
        let (creation, id, _) = try await installingDesktop(supervisor)
        store.setConsole(Self.desktopConsole("progress 10"), of: id)
        try await eventually { try await desktopStep(in: supervisor) == .installingDesktop(fraction: 0.1) }
        let before = store.consoleReads.count
        let started = ContinuousClock.now

        try await Task.sleep(for: .seconds(2))

        let reads = store.consoleReads.count - before
        #expect(reads >= 1 && reads <= Int((ContinuousClock.now - started) / .seconds(1)) + 1)
        creation.cancel()
        _ = try? await creation.value
    }

    @Test func failsWithTheGuestsWordsOnAFailedLine() async throws {
        let supervisor = makeSupervisor()
        exitsOnPowerOff()
        let (creation, id, _) = try await installingDesktop(supervisor)

        store.setConsole(Self.desktopConsole("progress 3", "failed install: exit 100"), of: id)

        let failure = Self.desktopFailure("install: exit 100")
        await #expect(throws: failure) { try await creation.value }
        #expect(failure.explanation.text.quotesGuest)
        #expect(failure.description.contains("install: exit 100"))
        #expect(control.powerOffCount == 1, "the guest stays up after a failed step, so its worker ends it")
        #expect(try await state(of: "desk", in: supervisor) == .interrupted(.failed(failure.explanation)))
        #expect(await store.records[id] != nil, "Resume and Delete stay")
        #expect(await store.configurations[id] == nil)
    }

    @Test func failsWhenTheGuestStopsBeforeInstalled() async throws {
        let supervisor = makeSupervisor()
        let (creation, id, _) = try await installingDesktop(supervisor)
        store.setConsole(Self.desktopConsole("progress 50"), of: id)

        try await supervisor.report(.stopped, detail: nil, for: id)
        launcher.exit(9)

        await #expect(throws: Self.desktopStoppedEarly) { try await creation.value }
        #expect(
            try await state(of: "desk", in: supervisor) == .interrupted(.failed(Self.desktopStoppedEarly.explanation)))
    }

    // A guest that hangs in its power-off after `installed`, as a Debian 13 desktop's did.
    @Test func aGuestThatDoesNotStopAfterInstalledIsTurnedOff() async throws {
        let supervisor = makeSupervisor(desktopStopGrace: .seconds(1))
        let (creation, id, _) = try await installingDesktop(supervisor)
        let said = ContinuousClock.now
        store.setConsole(Self.desktopConsole("progress 100", "installed"), of: id)

        try await eventually { try await desktopStep(in: supervisor) == .finishing && control.powerOffCount == 1 }
        #expect(ContinuousClock.now - said >= .seconds(1), "the guest had its grace")
        #expect(control.stopCount == 0)
        launcher.exit(9)

        let machine = try await creation.value
        #expect(machine.source?.image == "debian-13-desktop")
        #expect(await store.configurations[id] == machine)
        #expect(await store.staged.isEmpty)
        let events = try await events(of: id, in: supervisor)
        #expect(events.filter { $0 == Self.turnedOff(after: "1 second") }.count == 1)
        #expect(events.last == .created)
    }

    @Test func progressOneHundredWithoutInstalledStillTimesOut() async throws {
        let supervisor = makeSupervisor(desktopSetUpTimeout: .seconds(3), desktopStopGrace: .milliseconds(100))
        exitsOnPowerOff()
        let (creation, id, _) = try await installingDesktop(supervisor)
        store.setConsole(Self.desktopConsole("progress 100"), of: id)
        try await eventually { try await desktopStep(in: supervisor) == .installingDesktop(fraction: 1) }

        await #expect(throws: ServiceError.installationFailed("The desktop was not installed in time.")) {
            try await creation.value
        }
        #expect(await store.configurations[id] == nil)
        let notices = try await events(of: id, in: supervisor).filter {
            if case .state(.running, let detail?) = $0 { detail.contains("turn itself off") } else { false }
        }
        #expect(notices.isEmpty)
    }

    @Test func resumeStagesTheDesktopAgain() async throws {
        let supervisor = makeSupervisor()
        exitsOnPowerOff()
        let (creation, id, _) = try await installingDesktop(supervisor)
        store.setConsole(Self.desktopConsole("failed update: exit 100"), of: id)
        _ = try? await creation.value
        store.setConsole("", of: id)
        launcher.nextWorker = 10

        let resumed = Task { try await supervisor.resumeCreation(named: "desk") }
        try await eventually(every: .milliseconds(5)) { launcher.launched.count == 2 }
        let assignment = try await supervisor.checkIn(id, worker: 10, control: control)
        try await supervisor.report(.running, detail: nil, for: id)
        #expect(!assignment.opensWindow)
        #expect(await store.restaged == [id])
        #expect(await store.seeds[id]?.desktop == .xfce, "the disk and seed staged again")
        store.setConsole(Self.desktopConsole("progress 100", "installed"), of: id)
        try await supervisor.report(.stopped, detail: nil, for: id)
        launcher.exit(10)

        #expect(try await resumed.value.source?.image == "debian-13-desktop")
    }

    @Test func theDesktopSetUpHasItsOwnLimit() async throws {
        let supervisor = makeSupervisor(desktopSetUpTimeout: .milliseconds(300))
        exitsOnPowerOff()
        let (creation, _, _) = try await installingDesktop(supervisor)

        await #expect(throws: ServiceError.installationFailed("The desktop was not installed in time.")) {
            try await creation.value
        }
    }

    @Test func cancellingADesktopSetUpEndsTheWorkerFirst() async throws {
        let supervisor = makeSupervisor()
        let (creation, _, _) = try await installingDesktop(supervisor)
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

    @Test func aStoppedDesktopSetUpSaysSo() async throws {
        let supervisor = makeSupervisor()
        let (creation, id, _) = try await installingDesktop(supervisor)
        try await supervisor.report(.stopping, detail: nil, for: id)
        try await supervisor.report(.stopped, detail: nil, for: id)
        launcher.exit(9)

        await #expect(throws: ServiceError.installationFailed("The desktop's set-up was stopped before it finished.")) {
            try await creation.value
        }
    }

    // What a daemon that died during the set-up leaves; its own launcher keeps worker 9 running for the next one.
    func desktopLeftBehind() async throws -> (id: VirtualMachineID, assignment: MachineAssignment) {
        let gone = FakeWorkerLauncher()
        let first = makeSupervisor(workerExit: .milliseconds(10), launcher: gone)
        let creation = Task { try await first.createMachine(Self.desktopRequest) }
        let id = try await launchedWorker(by: gone)
        let assignment = try await first.checkIn(id, worker: 9, control: control)
        try await first.report(.running, detail: nil, for: id)
        let record = try #require(await store.records[id])
        let staged = try #require(await store.staged[id])
        creation.cancel()
        _ = try? await creation.value
        await store.record(record)
        _ = try await store.stage(staged)
        return (id, assignment)
    }

    enum AdoptedEnd: String, CaseIterable, Sendable {
        case installed, installedAndRunning, failedLine, stoppedEarly
    }

    // The same step, console check, limit, grace and outcome as a set-up started here.
    @Test(arguments: AdoptedEnd.allCases)
    func adoptedDesktopCreationKeepsItsChecks(_ end: AdoptedEnd) async throws {
        let (id, assignment) = try await desktopLeftBehind()
        let restarted = makeSupervisor(
            rejoinGrace: .seconds(10), desktopStopGrace: end == .installedAndRunning ? .seconds(1) : .seconds(2 * 60))
        await restarted.resume()
        exitsOnPowerOff()

        _ = try await restarted.rejoin(assignment, state: .running, worker: 9, control: control)

        #expect(try await desktopStep(in: restarted) == .installingDesktop(fraction: nil))
        store.setConsole(Self.desktopConsole("progress 40"), of: id)
        try await eventually { try await desktopStep(in: restarted) == .installingDesktop(fraction: 0.4) }
        switch end {
        case .installed:
            store.setConsole(Self.desktopConsole("progress 40", "progress 100", "installed"), of: id)
            try await restarted.report(.stopped, detail: nil, for: id)
            launcher.exit(9)
            // The library keeps the machine before osmatesd records its creation.
            try await eventually { try await events(of: id, in: restarted).last == .created }
            #expect(await store.configurations[id] != nil)
        case .installedAndRunning:
            let powerOffs = control.powerOffCount
            store.setConsole(Self.desktopConsole("progress 40", "progress 100", "installed"), of: id)
            try await eventually(timeout: .seconds(30)) { try await events(of: id, in: restarted).last == .created }
            #expect(control.powerOffCount == powerOffs + 1)
            #expect(try await events(of: id, in: restarted).contains(Self.turnedOff(after: "1 second")))
            #expect(await store.configurations[id] != nil)
        case .failedLine:
            let started = ContinuousClock.now
            store.setConsole(Self.desktopConsole("progress 40", "failed sleep: exit 1"), of: id)
            try await eventually { try await state(of: "desk", in: restarted) != nil && control.powerOffCount == 1 }
            #expect(ContinuousClock.now - started < .seconds(2))
            try await eventually {
                try await state(of: "desk", in: restarted)
                    == .interrupted(.failed(Self.desktopFailure("sleep: exit 1").explanation))
            }
        case .stoppedEarly:
            try await restarted.report(.stopped, detail: nil, for: id)
            launcher.exit(9)
            try await eventually {
                try await state(of: "desk", in: restarted)
                    == .interrupted(.failed(Self.desktopStoppedEarly.explanation))
            }
        }
    }
}
