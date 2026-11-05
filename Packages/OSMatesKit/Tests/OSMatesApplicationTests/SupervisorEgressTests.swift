import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// osmatesd's side of network access: the worker applies, osmatesd records, the person restarts, logs outlive
// machines (ADR-0086 decisions 5, 13 and 16).
@Suite(.timeLimit(.minutes(1))) struct SupervisorEgressTests {
    let networks = FakeNetworkProvider()
    let launcher = FakeWorkerLauncher()
    let control = FakeMachineControl()
    let store = FakeMachineStore()
    let library: MachineLibrary
    static let folder = URL(filePath: "/tmp/OSMates/Egress", directoryHint: .isDirectory)
    static let allowlist = EgressPolicy(mode: .allowlist, rules: [try! EgressRule("example.com")])

    init() {
        library = .fake(store: store, egressFolder: Self.folder)
    }

    func makeSupervisor(quickAnswer: Duration = .seconds(10)) -> VirtualMachineSupervisor {
        VirtualMachineSupervisor(
            networks: networks, launcher: launcher, library: library, hostNetwork: FakeHostNetwork(),
            processes: FakeProcessMonitor(running: [4242]), processIdentifier: 100, version: "1.0",
            timing: VirtualMachineSupervisor.Timing(
                rejoinGrace: .milliseconds(50), stopTimeout: .milliseconds(300), quickAnswer: quickAnswer))
    }

    func machine(_ supervisor: VirtualMachineSupervisor, egress: EgressPolicy? = nil) async throws
        -> MachineConfiguration
    {
        var request = MachineRequest(
            name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30)
        request.egress = egress
        return try await supervisor.createMachine(request)
    }

    func running(_ supervisor: VirtualMachineSupervisor) async throws -> MachineConfiguration {
        let machine = try await machine(supervisor)
        _ = try await supervisor.startMachine(named: "dev")
        _ = try await supervisor.checkIn(machine.id, worker: 4242, control: control)
        try await supervisor.report(.running, detail: nil, for: machine.id)
        return machine
    }

    @Test func createsOpenMachinesAndARequestSetsAPolicy() async throws {
        let supervisor = makeSupervisor()
        #expect(try await machine(supervisor).egressPolicy == .open)
        let limited = try await supervisor.createMachine(
            MachineRequest(
                name: "box", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30,
                egress: Self.allowlist))
        #expect(limited.egress == Self.allowlist)
    }

    @Test func clonesKeepTheSourcePolicy() async throws {
        let supervisor = makeSupervisor()
        _ = try await machine(supervisor, egress: Self.allowlist)
        let clone = try await supervisor.cloneMachine(CloneRequest(source: "dev", name: "copy"))
        #expect(clone.egress == Self.allowlist)
        let narrower = try await supervisor.cloneMachine(CloneRequest(source: "dev", name: "shut", egress: .blocked))
        #expect(narrower.egress == .blocked)
    }

    @Test func specNamesTheEgressLogById() async throws {
        let supervisor = makeSupervisor()
        let machine = try await machine(supervisor)
        #expect(library.spec(for: machine).egressLog == EgressLogs.file(of: machine.id, in: Self.folder))
    }

    @Test func recordsAStoppedMachinesChangeForItsNextStart() async throws {
        let supervisor = makeSupervisor()
        _ = try await machine(supervisor)
        let info = try await supervisor.change(.egress(.mode(.blocked)), of: "dev")
        #expect(info.egress?.applied == .atNextStart)
        #expect(info.configuration?.egress == .blocked)
    }

    @Test func appliesAnEgressEditOnTheWorkerThenRecordsIt() async throws {
        let supervisor = makeSupervisor()
        _ = try await running(supervisor)
        let info = try await supervisor.change(.egress(.mode(.blocked)), of: "dev")
        #expect(control.appliedEgress == [.blocked])
        #expect(info.egress?.applied == .detached)
        #expect(try await library.machine(named: "dev").egress == .blocked)
        let events = try await supervisor.events(after: nil, of: "dev", waiting: .zero).map(\.kind)
        #expect(events.contains(.egressChanged(EgressChange(mode: .blocked, path: .direct, restartNeeded: false))))
    }

    @Test func returnsRestartNeededForADirectRunNarrowedToAnAllowlist() async throws {
        let supervisor = makeSupervisor()
        _ = try await running(supervisor)
        let info = try await supervisor.change(.egress(.replace(Self.allowlist)), of: "dev")
        #expect(info.egress?.applied == .detachedUntilRestart)
        #expect(info.egress?.restartNeeded == true)
    }

    @Test func refusesAnAllowlistOnADirectSpecFileRunButBlocks() async throws {
        let supervisor = makeSupervisor()
        let spec = Fixtures.spec(name: "file")
        _ = try await supervisor.start(spec)
        _ = try await supervisor.checkIn(spec.id, worker: 4242, control: control)
        try await supervisor.report(.running, detail: nil, for: spec.id)
        await #expect(throws: ServiceError.egressAllowlistNeedsSpec(machine: "file")) {
            try await supervisor.change(.egress(.replace(Self.allowlist)), of: "file")
        }
        let blocked = try await supervisor.change(.egress(.mode(.blocked)), of: "file")
        #expect(blocked.egress?.policy == .blocked)
    }

    @Test func refusesAnEgressEditWhileStartingAsWorkerNotReady() async throws {
        let supervisor = makeSupervisor()
        let machine = try await machine(supervisor)
        _ = try await supervisor.startMachine(named: "dev")
        _ = try await supervisor.checkIn(machine.id, worker: 4242, control: control)
        await #expect(throws: ServiceError.workerNotReady(machine.id)) {
            try await supervisor.change(.egress(.mode(.blocked)), of: "dev")
        }
    }

    @Test func refusesAWideningAgentEdit() async throws {
        let supervisor = makeSupervisor()
        _ = try await machine(supervisor, egress: .blocked)
        await #expect {
            try await supervisor.change(.egress(.mode(.open)), of: "dev", narrowingOnly: true)
        } throws: { error in
            guard case ServiceError.notPermitted(let denial) = error else { return false }
            return denial.reason == .personOnly
        }
        let narrowed = try await supervisor.change(.egress(.mode(.blocked)), of: "dev", narrowingOnly: true)
        #expect(narrowed.configuration?.egress == .blocked)
    }

    @Test func refusesToRestartASpecFileMachine() async throws {
        let supervisor = makeSupervisor()
        let spec = Fixtures.spec(name: "file")
        _ = try await supervisor.start(spec)
        await #expect {
            try await supervisor.restart(named: "file")
        } throws: { error in
            guard case ServiceError.invalidInput(let words) = error else { return false }
            return words.contains("spec file")
        }
    }

    func eventually(_ condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !(try await condition()), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await condition())
    }

    // The person's restart stops the machine as `vm stop` does, then starts it with the run's window choice, which
    // applies a waiting allowlist (ADR-0086 decision 5).
    @Test func restartsAMachineForThePerson() async throws {
        let supervisor = makeSupervisor()
        let machine = try await machine(supervisor)
        _ = try await supervisor.startMachine(named: "dev", options: StartOptions(opensWindow: false))
        let worker: Int32 = 4242
        #expect(try await !supervisor.checkIn(machine.id, worker: worker, control: control).opensWindow)
        try await supervisor.report(.running, detail: nil, for: machine.id)

        let restart = Task { try await supervisor.restart(named: "dev") }
        try await eventually { control.stopCount > 0 }
        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        launcher.exit(worker)
        _ = try await restart.value
        #expect(launcher.launched == [machine.id, machine.id])
        let again = try await supervisor.checkIn(machine.id, worker: worker, control: control)
        #expect(!again.opensWindow, "the run's window choice")
    }

    // A start, stop or delete meanwhile ends the restart; the machine stays as that left it.
    @Test func aStopMeanwhileCancelsThePersonsRestart() async throws {
        let supervisor = makeSupervisor()
        let machine = try await running(supervisor)
        let restart = Task { try await supervisor.restart(named: "dev") }
        try await eventually { control.stopCount > 0 }
        _ = try? await supervisor.stop(machine.id, force: true, workspace: .take, discardingMemory: false)
        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        launcher.exit(4242)
        await #expect {
            _ = try await restart.value
        } throws: { error in
            guard case ServiceError.invalidInput(let words) = error else { return false }
            return words.contains("gave way")
        }
        #expect(launcher.launched == [machine.id], "no second start")
    }

    @Test func refusesToRestartAStoppedMachine() async throws {
        let supervisor = makeSupervisor()
        _ = try await machine(supervisor)
        await #expect(throws: ServiceError.machineNotRunning("dev")) { try await supervisor.restart(named: "dev") }
    }

    @Test func readsTheEgressLogByIdAfterDeletion() async throws {
        let supervisor = makeSupervisor()
        let log = FakeEgressLog()
        await supervisor.keepEgressLogs(log, in: Self.folder)
        let machine = try await machine(supervisor)
        try log.append(
            [.dns("example.org", type: "A", decision: .refused, reason: .noRule, machine: machine.id)],
            to: EgressLogs.file(of: machine.id, in: Self.folder))
        try await supervisor.deleteMachine(named: "dev")
        let text = try await supervisor.log(.egress, of: machine.id.description, limit: 4096)
        #expect(text.contains("example.org"))
        await #expect(throws: ServiceError.self) {
            _ = try await supervisor.log(.egress, of: VirtualMachineID().description, limit: 4096)
        }
    }

    @Test func purgesOldLogsButNotRunningOnes() async throws {
        let supervisor = makeSupervisor()
        let log = FakeEgressLog()
        let running = try await running(supervisor)
        let gone = VirtualMachineID()
        for id in [running.id, gone] {
            let file = EgressLogs.file(of: id, in: Self.folder)
            try log.append([.policy(.blocked, path: nil, machine: id)], to: file)
            log.setWritten(file, at: .now.addingTimeInterval(-15 * 24 * 3600))
        }
        await supervisor.keepEgressLogs(log, in: Self.folder, every: .seconds(3600))
        try await eventually { log.files.count == 1 }
        #expect(log.files.map(\.lastPathComponent) == ["\(running.id).jsonl"])
    }

    // A restarted osmatesd learns what runs as workers rejoin; its first purge waits for them.
    @Test func waitsForRejoinsBeforeItsFirstPurge() async throws {
        let first = makeSupervisor()
        let machine = try await running(first)
        let log = FakeEgressLog()
        let file = EgressLogs.file(of: machine.id, in: Self.folder)
        try log.append([.policy(.open, path: .direct, machine: machine.id)], to: file)
        log.setWritten(file, at: .now.addingTimeInterval(-15 * 24 * 3600))
        let restarted = makeSupervisor()
        await restarted.keepEgressLogs(log, in: Self.folder, every: .seconds(3600))
        _ = try await restarted.rejoin(
            MachineAssignment(spec: library.spec(for: machine)), state: .running, worker: 4242, control: control)
        try await Task.sleep(for: .milliseconds(150))
        #expect(log.files.map(\.lastPathComponent) == ["\(machine.id).jsonl"])
    }

    @Test func recordsTheWorkersPolicyOnRejoin() async throws {
        let first = makeSupervisor()
        let machine = try await running(first)
        var spec = library.spec(for: machine)
        spec.egress = .blocked
        control.egressRun.policy = .blocked
        let restarted = makeSupervisor()
        _ = try await restarted.rejoin(
            MachineAssignment(spec: spec), state: .running, worker: 4242, control: control)
        try await Task.sleep(for: .milliseconds(100))
        #expect(try await library.machine(named: "dev").egress == .blocked)
    }

    // The worker applied a change whose answer the lost connection took: its rejoin to the same osmatesd records it.
    @Test func recordsAChangeWhoseAnswerWasLostWhenItsWorkerRejoins() async throws {
        let supervisor = makeSupervisor()
        let machine = try await running(supervisor)
        control.lostEgressAnswer = .workerNotReady(machine.id)
        await #expect(throws: (any Error).self) { try await supervisor.change(.egress(.mode(.blocked)), of: "dev") }
        #expect(control.appliedEgress == [.blocked])
        #expect(try await supervisor.egressPolicy(of: "dev") == .open)
        var spec = library.spec(for: machine)
        spec.egress = .blocked
        let renewed = try await supervisor.rejoin(
            MachineAssignment(spec: spec), state: .running, worker: 4242, control: control)
        #expect(renewed.spec.egress == .blocked)
        #expect(try await supervisor.egressPolicy(of: "dev") == .blocked)
        #expect(try await library.machine(named: "dev").egress == .blocked)
    }

    // A change that reached the worker after the rejoin's message stays: the rejoin waits for its turn, then leaves it.
    @Test func aRejoinTakesBackNoChangeMadeAfterItsMessage() async throws {
        let supervisor = makeSupervisor()
        let machine = try await running(supervisor)
        let before = library.spec(for: machine)
        control.hang("applyEgress")
        let change = Task { try await supervisor.change(.egress(.mode(.blocked)), of: "dev") }
        try await eventually { control.held("applyEgress") == 1 }
        let rejoin = Task {
            try await supervisor.rejoin(
                MachineAssignment(spec: before), state: .running, worker: 4242, control: control)
        }
        try await Task.sleep(for: .milliseconds(100))
        control.answer("applyEgress")
        _ = try await change.value
        #expect(try await rejoin.value.spec.egress == .blocked)
        #expect(try await library.machine(named: "dev").egress == .blocked)
    }

    // The rejoin's message is older than a change that reached the worker and whose answer was lost.
    @Test func aRejoinBehindAChangeWhoseAnswerWasLostRecordsTheWorkersPolicy() async throws {
        let supervisor = makeSupervisor()
        let machine = try await running(supervisor)
        let before = library.spec(for: machine)
        control.hang("applyEgress")
        control.lostEgressAnswer = .workerNotReady(machine.id)
        let change = Task { try await supervisor.change(.egress(.mode(.blocked)), of: "dev") }
        try await eventually { control.held("applyEgress") == 1 }
        let rejoin = Task {
            try await supervisor.rejoin(
                MachineAssignment(spec: before), state: .running, worker: 4242, control: control)
        }
        try await Task.sleep(for: .milliseconds(100))
        control.answer("applyEgress")
        await #expect(throws: (any Error).self) { try await change.value }
        #expect(control.appliedEgress == [.blocked])
        #expect(try await rejoin.value.spec.egress == .blocked)
        #expect(try await supervisor.egressPolicy(of: "dev") == .blocked)
        #expect(try await library.machine(named: "dev").egress == .blocked)
    }

    // A change past its deadline arrives after the rejoin settled, and applies nothing.
    @Test func aChangeLeftPastItsDeadlineAppliesNothingOnceARejoinSettled() async throws {
        let supervisor = makeSupervisor(quickAnswer: .milliseconds(200))
        let machine = try await running(supervisor)
        let before = library.spec(for: machine)
        control.hang("applyEgress")
        await #expect(throws: (any Error).self) { try await supervisor.change(.egress(.mode(.blocked)), of: "dev") }
        let renewed = try await supervisor.rejoin(
            MachineAssignment(spec: before), state: .running, worker: 4242, control: control)
        #expect(renewed.spec.egress == nil)
        control.answer("applyEgress")
        try await Task.sleep(for: .milliseconds(100))
        #expect(control.appliedEgress.isEmpty, "the late change applied nothing")
        #expect(control.egressRun.policy == .open)
        #expect(try await library.machine(named: "dev").egressPolicy == .open)
        _ = try await supervisor.change(.egress(.mode(.blocked)), of: "dev")
        #expect(control.appliedEgress == [.blocked])
        #expect(try await library.machine(named: "dev").egress == .blocked)
    }

    // Open is nothing new for the record after a lost answer, but widens the worker's Blocked.
    @Test func checksAnAgentsEditAgainstTheWorkersPolicyAfterALostAnswer() async throws {
        let supervisor = makeSupervisor()
        let machine = try await running(supervisor)
        control.lostEgressAnswer = .workerNotReady(machine.id)
        await #expect(throws: (any Error).self) { try await supervisor.change(.egress(.mode(.blocked)), of: "dev") }
        #expect(try await supervisor.egressPolicy(of: "dev") == .open)
        await #expect {
            try await supervisor.change(.egress(.mode(.open)), of: "dev", narrowingOnly: true)
        } throws: { error in
            guard case ServiceError.notPermitted(let denial) = error else { return false }
            return denial.reason == .personOnly
        }
        #expect(control.appliedEgress == [.blocked])
        #expect(try await library.machine(named: "dev").egress == .blocked)
    }

    // A stopped machine's status names the path its next start takes, which `vm info` and the pane read (ADR-0153).
    @Test func aStoppedMachineSaysWhichPathItTakes() async throws {
        let supervisor = makeSupervisor()
        _ = try await machine(supervisor)
        let info = try await supervisor.info(of: "dev", includingSpace: false)
        #expect(info.egress?.pathFollowsPolicy == true, "a Linux machine on Virtualization.framework")
        #expect(info.egress?.macReach(atNextStart: true) == .kernel)
        try await store.update(
            MachineConfiguration(
                name: "win", operatingSystem: .windows, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
                network: .nat(macAddress: .randomLocallyAdministered()), display: DisplaySpec(width: 1600, height: 900),
                account: GuestAccount(user: "dat")))
        let engine = try await supervisor.info(of: "win", includingSpace: false)
        #expect(engine.egress?.policy == .open)
        #expect(engine.egress?.pathFollowsPolicy == false, "a Windows machine on OSMates' engine")
        #expect(engine.egress?.macReach(atNextStart: true) == .allButLoopback, "filtered on every start")
    }
}
