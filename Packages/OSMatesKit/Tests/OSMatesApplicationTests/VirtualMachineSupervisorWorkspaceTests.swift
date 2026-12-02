import CryptoKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

// A stop never fails over a workspace: an ephemeral machine's stop takes the diff first, and a machine whose diff was
// not taken is kept until `workspace diff` or a delete (ADR-0082 point 11).
@Suite(.timeLimit(.minutes(1))) struct VirtualMachineSupervisorWorkspaceTests {
    let store = FakeMachineStore()
    let host = FakeHostFileSystem()
    let git = FakeHostGit()
    let launcher = FakeWorkerLauncher()
    let processes = FakeProcessMonitor(running: [4242])
    let guest = ScriptedGuest()
    let control: FakeMachineControl
    let library: MachineLibrary
    let supervisor: VirtualMachineSupervisor
    static let diffs = URL(filePath: "/Users/me/Library/Application Support/OSMates/Workspaces")
    static let end = WorkspaceSyncTests.record(["end": true, "scanned": 1])

    init() {
        let guest = guest
        control = FakeMachineControl(
            guest: FakeGuestAgent { command in
                guest.given.withLock { $0.append(command) }
                if command.arguments.contains("workspace") { return guest.changes.withLock { $0 } }
                return GuestCommandResult(exitCode: 0)
            })
        library = .fake(store: store)
        supervisor = Self.supervisor(launcher: launcher, library: library, git: git, host: host, processes: processes)
        guest.changes.withLock {
            $0 = GuestCommandResult(
                exitCode: 0, standardOutput: WorkspaceSyncTests.file("a.txt", "modified", "b\n") + Self.end)
        }
    }

    func makeSupervisor(stopTimeout: Duration = .seconds(5), diffAtStop: Duration = .seconds(60))
        -> VirtualMachineSupervisor
    {
        Self.supervisor(
            launcher: launcher, library: library, git: git, host: host, processes: processes, stopTimeout: stopTimeout,
            diffAtStop: diffAtStop)
    }

    static func supervisor(
        launcher: FakeWorkerLauncher, library: MachineLibrary, git: FakeHostGit, host: FakeHostFileSystem,
        processes: FakeProcessMonitor = FakeProcessMonitor(), stopTimeout: Duration = .seconds(5),
        diffAtStop: Duration = .seconds(60)
    ) -> VirtualMachineSupervisor {
        VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: launcher, library: library, hostNetwork: FakeHostNetwork(),
            processes: processes, processIdentifier: 1, version: "1",
            timing: VirtualMachineSupervisor.Timing(
                rejoinGrace: .milliseconds(10), stopTimeout: stopTimeout, workspaceAgentWait: .milliseconds(500),
                workspaceDiffAtStop: diffAtStop),
            workspaceTools: WorkspaceSync.Tools(git: git, host: host, diffs: Self.diffs, silence: .seconds(2)))
    }

    // A running sandbox with a workspace of one file.
    func sandbox(
        worker: Int32 = 7, ephemeral: Bool = true, display: DisplaySpec? = nil,
        on supervisor: VirtualMachineSupervisor? = nil
    ) async throws -> MachineConfiguration {
        let supervisor = supervisor ?? self.supervisor
        var machine = try await supervisor.createMachine(
            MachineRequest(
                name: "sbx", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30, display: display))
        machine.isEphemeral = ephemeral
        try await store.update(machine)
        try await run(machine, worker: worker, on: supervisor)
        host[file: "/Users/me/app/a.txt"] = Data("a\n".utf8)
        _ = try await supervisor.pushWorkspace(WorkspaceRequest(folder: "/Users/me/app"), to: "sbx", replace: false) {
            _ in
        }
        return try await library.machine(named: "sbx")
    }

    func run(_ machine: MachineConfiguration, worker: Int32 = 7, on supervisor: VirtualMachineSupervisor? = nil)
        async throws
    {
        let supervisor = supervisor ?? self.supervisor
        _ = try await supervisor.startMachine(named: machine.name)
        _ = try await supervisor.checkIn(machine.id, worker: worker, control: control)
        try await supervisor.report(.running, detail: nil, for: machine.id)
    }

    static let agent = "/usr/local/bin/osmates-agent"

    func isGone(_ machine: MachineConfiguration) async -> Bool {
        await store.configurations[machine.id] == nil
    }

    func events(of machine: MachineConfiguration) async throws -> [VirtualMachineEvent.Kind] {
        try await supervisor.events(after: nil, of: machine.id.description, waiting: .zero).map(\.kind)
    }

    func diffs() -> Int {
        guest.given.withLock { $0.filter { $0.arguments.contains("workspace") }.count }
    }

    @Test func aStopAnswersAtOnceTakesTheDiffThenStopsAndDeletes() async throws {
        let machine = try await sandbox()
        let path = try #require(try await supervisor.stop(machine.id, force: false, workspace: .take))
        #expect(path.hasPrefix(Self.diffs.path(percentEncoded: false) + "/sbx/sbx-") && path.hasSuffix(".patch"))
        try await eventually(timeout: .seconds(20)) { control.stopCount > 0 }
        #expect(diffs() == 1, "the diff came first, then the worker's stop")
        #expect(host[file: path] != nil)
        #expect(
            try await events(of: machine).contains {
                if case .workspaceDiffTaken(path, 1, 0, true) = $0 { true } else { false }
            })
        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        launcher.exit(7)
        try await eventually(timeout: .seconds(20)) { await isGone(machine) }
    }

    // The end of the process that owns a sandbox, as an MCP session's, stops it as `vm stop` does.
    @Test func anOwnersEndTakesTheDiff() async throws {
        _ = try await supervisor.createMachine(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        let machine = try await supervisor.clone(
            CloneRequest(source: "dev", name: "sbx", isEphemeral: true, ownerProcess: 4242))
        try await run(machine)
        host[file: "/Users/me/app/a.txt"] = Data("a\n".utf8)
        _ = try await supervisor.pushWorkspace(WorkspaceRequest(folder: "/Users/me/app"), to: "sbx", replace: false) {
            _ in
        }

        processes.exit(4242)

        try await eventually(timeout: .seconds(20)) { control.stopCount > 0 }
        #expect(diffs() == 1, "the diff came first, then the worker's stop")
        #expect(
            try await events(of: machine).contains {
                if case .workspaceDiffTaken(_, 1, 0, true) = $0 { true } else { false }
            })
        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        launcher.exit(7)
        try await eventually(timeout: .seconds(20)) { await isGone(machine) }
    }

    // The answer names the diff while its program still runs in the guest.
    @Test func aStopAnswersBeforeItsDiffEnds() async throws {
        let machine = try await sandbox()
        let before = control.guest.spawns
        control.guest.endless = [Self.agent]
        _ = try #require(try await supervisor.stop(machine.id, force: false, workspace: .take))
        try await eventually(timeout: .seconds(20)) { control.guest.spawns > before }
        #expect(control.stopCount == 0, "the machine runs while the diff does")
        try await eventually(timeout: .seconds(20)) { control.stopCount > 0 }
        try await supervisor.report(.stopped, detail: nil, for: machine.id)
    }

    @Test func anAgentThatDoesNotAnswerKeepsTheMachineWithItsWorkspace() async throws {
        let machine = try await sandbox()
        control.guest.answering = .silent
        _ = try await supervisor.stop(machine.id, force: false, workspace: .take)
        try await eventually(timeout: .seconds(20)) { control.stopCount > 0 }
        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        try await eventually(timeout: .seconds(20)) {
            try await library.machine(named: "sbx").workspace?.outstanding != nil
        }
        let gone = await isGone(machine)
        #expect(!gone && diffs() == 0)
        #expect(try await library.machine(named: "sbx").workspace?.outstanding?.contains("did not answer") == true)
        #expect(try await events(of: machine).contains { if case .workspaceKept = $0 { true } else { false } })
    }

    // The person's pause ends before the diff, as it does before any stop (ADR-0048 point 15), and the machine stays
    // stopping while its worker reports the resume.
    @Test func aStopOfASandboxThePersonPausedTakesTheDiff() async throws {
        let machine = try await sandbox()
        control.pauseHoldsTheGuest = true
        control.onResume = { [supervisor] in try? await supervisor.report(.running, detail: nil, for: machine.id) }
        try await supervisor.pause(machine.id)
        try await supervisor.report(
            .paused, detail: PauseReason.person.description, pauseReason: .person, for: machine.id)

        let path = try #require(try await supervisor.stop(machine.id, force: false, workspace: .take))

        try await eventually(timeout: .seconds(20)) { control.stopCount > 0 }
        #expect(control.pauseCalls == ["pause", "resume"])
        #expect(diffs() == 1 && host[file: path] != nil, "the diff came after the resume, then the worker's stop")
        let kinds = try await events(of: machine)
        let paused = try #require(kinds.lastIndex { if case .state(.paused, _) = $0 { true } else { false } })
        #expect(!kinds[paused...].contains { if case .state(.running, _) = $0 { true } else { false } })
        let status = try await supervisor.virtualMachines().first { $0.id == machine.id }
        #expect(status?.state == .stopping)
        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        launcher.exit(7)
        try await eventually(timeout: .seconds(20)) { await isGone(machine) }
    }

    // A resume of the person's meanwhile leaves nothing to lift, and the diff goes on.
    @Test func aStopOfASandboxThePersonResumedMeanwhileTakesTheDiff() async throws {
        let machine = try await sandbox()
        try await supervisor.pause(machine.id)
        try await supervisor.report(
            .paused, detail: PauseReason.person.description, pauseReason: .person, for: machine.id)
        control.pauseRefusal = .notPaused(machine.id)

        let path = try #require(try await supervisor.stop(machine.id, force: false, workspace: .take))

        try await eventually(timeout: .seconds(20)) { control.stopCount > 0 }
        #expect(control.pauseCalls == ["pause", "resume"])
        #expect(diffs() == 1 && host[file: path] != nil)
        let status = try await supervisor.virtualMachines().first { $0.id == machine.id }
        #expect(status?.state == .stopping)
        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        launcher.exit(7)
        try await eventually(timeout: .seconds(20)) { await isGone(machine) }
    }

    // A hold of the host's stays, and the stop names no diff: the machine is kept with the hold as the reason.
    @Test func aStopOfASandboxTheHostHoldsKeepsItAndSaysWhy() async throws {
        let machine = try await sandbox()
        let hold = PauseReason.volumeLow(path: "/Users/me/Library", resumesAt: 6 << 30)
        try await supervisor.report(.paused, detail: hold.description, pauseReason: hold, for: machine.id)

        #expect(try await supervisor.stop(machine.id, force: false, workspace: .take) == nil)

        try await eventually(timeout: .seconds(20)) { control.stopCount > 0 }
        #expect(control.pauseCalls.isEmpty && diffs() == 0)
        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        try await eventually(timeout: .seconds(20)) {
            try await library.machine(named: "sbx").workspace?.outstanding != nil
        }
        #expect(
            try await library.machine(named: "sbx").workspace?.outstanding
                == "it was paused because the volume holding /Users/me/Library is nearly full")
        #expect(await !isGone(machine))
    }

    @Test func anAgentThatFailsKeepsTheMachineWithItsReason() async throws {
        let machine = try await sandbox()
        control.guest.disconnect()
        _ = try await supervisor.stop(machine.id, force: false, workspace: .take)
        try await eventually(timeout: .seconds(20)) { control.stopCount > 0 }
        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        try await eventually(timeout: .seconds(20)) {
            try await library.machine(named: "sbx").workspace?.outstanding != nil
        }
        let reason = try await library.machine(named: "sbx").workspace?.outstanding
        #expect(reason?.contains("The connection is closed.") == true)
        #expect(reason?.contains("did not answer") == false)
    }

    @Test func aListThatSendsNothingKeepsTheMachine() async throws {
        let machine = try await sandbox()
        control.guest.endless = [Self.agent]
        _ = try await supervisor.stop(machine.id, force: false, workspace: .take)
        try await eventually(timeout: .seconds(20)) { control.stopCount > 0 }
        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        try await eventually(timeout: .seconds(20)) {
            try await library.machine(named: "sbx").workspace?.outstanding != nil
        }
        #expect(try await library.machine(named: "sbx").workspace?.outstanding?.contains("sent nothing") == true)
    }

    // ADR-0060's bound starts once the diff has ended.
    @Test func aDiffMayOutlastTheStopsBound() async throws {
        let supervisor = makeSupervisor(stopTimeout: .milliseconds(500))
        let machine = try await sandbox(on: supervisor)
        control.guest.endless = [Self.agent]
        _ = try await supervisor.stop(machine.id, force: false, workspace: .take)
        try await Task.sleep(for: .seconds(1))
        #expect(control.powerOffCount == 0 && launcher.forceTerminated.isEmpty && control.stopCount == 0)
        try await eventually(timeout: .seconds(20)) { control.stopCount > 0 }
        try await supervisor.report(.stopped, detail: nil, for: machine.id)
    }

    // A guest that keeps the list coming, as progress records do, holds a stop no longer than its bound.
    @Test func aStopsDiffHasABound() async throws {
        let supervisor = makeSupervisor(diffAtStop: .milliseconds(500))
        let machine = try await sandbox(on: supervisor)
        control.guest.endless = [Self.agent]
        _ = try await supervisor.stop(machine.id, force: false, workspace: .take)
        try await eventually(timeout: .seconds(20)) { control.stopCount > 0 }
        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        try await eventually(timeout: .seconds(20)) {
            try await library.machine(named: "sbx").workspace?.outstanding != nil
        }
        #expect(try await library.machine(named: "sbx").workspace?.outstanding?.contains("took longer than") == true)
    }

    // A push, a diff and a stop's diff share the bundle's workspace folder and the record.
    @Test func oneWorkspaceOperationAtATime() async throws {
        let machine = try await sandbox()
        control.guest.endless = [Self.agent]
        let before = control.guest.spawns
        let first = Task { try await supervisor.diffWorkspace(of: "sbx", output: "/Users/me/out/1.patch") { _ in } }
        try await eventually(timeout: .seconds(20)) { control.guest.spawns > before }
        await #expect(throws: ServiceError.self) {
            _ = try await supervisor.diffWorkspace(of: "sbx", output: "/Users/me/out/2.patch") { _ in }
        }
        await #expect(throws: ServiceError.self) {
            _ = try await supervisor.pushWorkspace(
                WorkspaceRequest(folder: "/Users/me/app"), to: "sbx", replace: true
            ) { _ in }
        }

        // A stop waits for the diff under way, then takes its own; the program under way stays endless.
        _ = try await supervisor.stop(machine.id, force: false, workspace: .take)
        control.guest.endless = []
        first.cancel()
        _ = await first.result
        try await eventually(timeout: .seconds(20)) { diffs() == 1 }
        try await eventually(timeout: .seconds(20)) { control.stopCount > 0 }
        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        launcher.exit(7)
        try await eventually(timeout: .seconds(20)) { await isGone(machine) }
    }

    // Only a stop that throws the disk away is forced (ADR-0060 point 4).
    @Test func aDiffOfAStoppedMachineThatStaysIsNeverForced() async throws {
        let supervisor = makeSupervisor(stopTimeout: .milliseconds(300))
        let machine = try await sandbox(ephemeral: false, on: supervisor)
        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        launcher.exit(7)

        let diff = Task { try await supervisor.diffWorkspace(of: "sbx", output: "/Users/me/out/p.patch") { _ in } }
        try await eventually(timeout: .seconds(20)) { launcher.launched.count == 2 }
        _ = try await supervisor.checkIn(machine.id, worker: 8, control: control)
        try await supervisor.report(.running, detail: nil, for: machine.id)
        _ = try await diff.value
        try await eventually(timeout: .seconds(20)) { control.stopCount > 0 }
        try await Task.sleep(for: .seconds(1))
        #expect(control.powerOffCount == 0 && launcher.forceTerminated.isEmpty)
        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        #expect(try await library.machine(named: "sbx").workspace != nil, "a machine that stays keeps its workspace")
    }

    @Test func aFailingDiffKeepsTheMachine() async throws {
        let machine = try await sandbox()
        guest.changes.withLock { $0 = GuestCommandResult(exitCode: 1, standardError: Data("broken".utf8)) }
        _ = try await supervisor.stop(machine.id, force: false, workspace: .take)
        try await eventually(timeout: .seconds(20)) { control.stopCount > 0 }
        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        try await eventually(timeout: .seconds(20)) {
            try await library.machine(named: "sbx").workspace?.outstanding != nil
        }
        #expect(try await library.machine(named: "sbx").workspace?.outstanding?.contains("broken") == true)
    }

    @Test func aForcedStopKeepsTheMachineWithoutADiff() async throws {
        let machine = try await sandbox()
        #expect(try await supervisor.stop(machine.id, force: true, workspace: .take) == nil)
        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        try await eventually(timeout: .seconds(20)) {
            try await library.machine(named: "sbx").workspace?.outstanding != nil
        }
        let gone = await isGone(machine)
        #expect(diffs() == 0 && !gone)
    }

    @Test(arguments: [WorkspaceAtStop.taken, .discard])
    func aRunsStopTakesNoDiff(_ workspace: WorkspaceAtStop) async throws {
        let machine = try await sandbox()
        #expect(try await supervisor.stop(machine.id, force: false, workspace: workspace) == nil)
        try await eventually(timeout: .seconds(20)) { control.stopCount > 0 }
        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        launcher.exit(7)
        try await eventually(timeout: .seconds(20)) { await isGone(machine) }
        #expect(diffs() == 0)
    }

    @Test func aMachineThatStoppedByItselfIsKeptAlsoByARestartedDaemon() async throws {
        let machine = try await sandbox()
        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        try await eventually(timeout: .seconds(20)) {
            try await library.machine(named: "sbx").workspace?.outstanding != nil
        }

        let restarted = makeSupervisor()
        await restarted.resume()
        try await Task.sleep(for: .milliseconds(100))
        let gone = await isGone(machine)
        #expect(!gone)
    }

    @Test func workspaceDiffStartsAKeptMachineWithoutAWindowThenDeletesIt() async throws {
        let machine = try await sandbox()
        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        launcher.exit(7)
        try await eventually(timeout: .seconds(20)) {
            try await library.machine(named: "sbx").workspace?.outstanding != nil
        }

        let diff = Task { try await supervisor.diffWorkspace(of: "sbx", output: "/Users/me/out/sbx.patch") { _ in } }
        try await eventually(timeout: .seconds(20)) { launcher.launched.count == 2 }
        let assignment = try await supervisor.checkIn(machine.id, worker: 8, control: control)
        #expect(!assignment.opensWindow)
        try await supervisor.report(.running, detail: nil, for: machine.id)
        try await eventually(timeout: .seconds(20)) { control.stopCount > 0 }
        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        launcher.exit(8)
        let result = try await diff.value
        #expect(result.patchPath == "/Users/me/out/sbx.patch" && host[file: result.patchPath] != nil)
        try await eventually(timeout: .seconds(20)) { await isGone(machine) }
    }

    // The worker refuses the wait for the agent while the host holds the machine (ADR-0073 point 2).
    @Test func workspaceDiffEndsAtOnceWhenTheHostHoldsTheMachineItStarted() async throws {
        let machine = try await sandbox()
        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        launcher.exit(7)
        try await eventually(timeout: .seconds(20)) {
            try await library.machine(named: "sbx").workspace?.outstanding != nil
        }
        let hold = PauseReason.volumeLow(path: "/Users/me/Library", resumesAt: 6 << 30)
        let paused = ServiceError.machinePaused(machine.id, hold.description)
        control.agentWaitRefusal = paused

        let diff = Task { try await supervisor.diffWorkspace(of: "sbx", output: "/Users/me/out/sbx.patch") { _ in } }
        try await eventually(timeout: .seconds(20)) { launcher.launched.count == 2 }
        _ = try await supervisor.checkIn(machine.id, worker: 8, control: control)
        let asked = ContinuousClock.now
        try await supervisor.report(.running, detail: nil, for: machine.id)

        await #expect(throws: paused) { _ = try await diff.value }
        #expect(ContinuousClock.now - asked < .seconds(5), "at the hold, not at the start's bound")
        try await eventually(timeout: .seconds(20)) { control.stopCount > 0 }
        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        launcher.exit(8)
        try await Task.sleep(for: .milliseconds(100))
        #expect(await !isGone(machine) && diffs() == 0)
        #expect(try await library.machine(named: "sbx").workspace?.outstanding != nil)
    }

    @Test func aRevertKeepsAWorkspacePushedBeforeItsSnapshot() async throws {
        var machine = try await sandbox()
        machine.isEphemeral = false
        try await store.update(machine)
        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        try await store.commitSnapshot(
            SnapshotRecord(name: "later", createdAt: .now, includesMemory: false, hardware: machine.hardware),
            screen: nil, of: machine.id)
        _ = try await supervisor.revert("sbx", to: "later")
        #expect(try await library.machine(named: "sbx").workspace != nil)
    }

    @Test func aCloneNeverTakesTheWorkspace() async throws {
        _ = try await sandbox()
        let clone = try await supervisor.clone(CloneRequest(source: "sbx", name: "copy"))
        #expect(clone.workspace == nil)
    }
}
