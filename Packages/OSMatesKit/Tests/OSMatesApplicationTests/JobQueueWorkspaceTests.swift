import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// Workspaces as jobs, and a throwaway run's workspace, whose diff the run takes itself (ADR-0082 point 12).
@Suite(.timeLimit(.minutes(1))) struct JobQueueWorkspaceTests {
    let store = FakeMachineStore()
    let host = FakeHostFileSystem()
    let git = FakeHostGit()
    let launcher = FakeWorkerLauncher()
    let guest = ScriptedGuest()
    let control: FakeMachineControl
    let library: MachineLibrary
    let supervisor: VirtualMachineSupervisor
    let jobs: JobQueue

    init() {
        let guest = guest
        control = FakeMachineControl(
            guest: FakeGuestAgent { command in
                guest.given.withLock { $0.append(command) }
                if command.arguments.contains("workspace") { return guest.list() }
                if command.arguments.first == "count" { return GuestCommandResult(exitCode: 0) }
                return GuestCommandResult(exitCode: 0, standardOutput: Data("ran".utf8))
            })
        library = .fake(store: store)
        supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: launcher, library: library, hostNetwork: FakeHostNetwork(),
            processes: FakeProcessMonitor(), processIdentifier: 1, version: "1",
            timing: VirtualMachineSupervisor.Timing(
                rejoinGrace: .milliseconds(10), stopTimeout: .seconds(5), workspaceAgentWait: .milliseconds(500)),
            workspaceTools: WorkspaceSync.Tools(
                git: git, host: host, diffs: URL(filePath: "/Users/dat/Diffs"), silence: .seconds(2)))
        jobs = JobQueue(service: supervisor, output: FakeJobOutputStore(), host: host, startTimeout: .seconds(5))
        host[file: "/Users/dat/app/a.txt"] = Data("a\n".utf8)
        guest.changes.withLock {
            $0 = GuestCommandResult(
                exitCode: 0,
                standardOutput: WorkspaceSyncTests.file("a.txt", "modified", "b\n")
                    + WorkspaceSyncTests.record(["end": true, "scanned": 1]))
        }
    }

    func eventually(_ condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while !(try await condition()), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await condition())
    }

    func diffs() -> Int {
        guest.given.withLock { $0.filter { $0.arguments.contains("workspace") }.count }
    }

    @Test func pushesAndDiffsAsJobs() async throws {
        let machine = try await supervisor.createMachine(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        _ = try await supervisor.startMachine(named: "dev")
        _ = try await supervisor.checkIn(machine.id, worker: 7, control: control)
        try await supervisor.report(.running, detail: nil, for: machine.id)

        let push = try await jobs.startJob(
            .workspacePush(machine: "dev", request: WorkspaceRequest(folder: "/Users/dat/app"), replace: false))
        #expect(push.kind == .workspacePush)
        let pushed = try await jobs.job(push.id, waiting: .seconds(10))
        guard case .workspace(let record) = pushed.result else {
            Issue.record("\(pushed)")
            return
        }
        #expect(record.folder == "/Users/dat/app" && record.files == 1)

        let diff = try await jobs.startJob(.workspaceDiff(machine: "dev", output: nil))
        #expect(diff.kind == .workspaceDiff)
        let taken = try await jobs.job(diff.id, waiting: .seconds(10))
        guard case .workspaceDiff(let result) = taken.result else {
            Issue.record("\(taken)")
            return
        }
        #expect(result.patchPath.hasPrefix("/Users/dat/Diffs/dev/dev-") && result.report.modified == 1)
        #expect(try await library.machine(named: "dev").workspace?.lastDiff?.patchPath == result.patchPath)
    }

    // The clone's worker checks in once it is launched; returns the job's end.
    func run(_ request: RunRequest, cancelling: Bool = false) async throws -> (JobStatus, VirtualMachineID) {
        let job = try await jobs.startJob(.run(request))
        try await eventually { !launcher.launched.isEmpty }
        let clone = try #require(launcher.launched.last)
        _ = try await supervisor.checkIn(clone, worker: 21, control: control)
        try await supervisor.report(.running, detail: nil, for: clone)
        if cancelling {
            try await eventually { control.guest.startedProcesses.count >= 2 }
            try await jobs.cancelJob(job.id)
        }
        try await eventually { control.stopCount + control.powerOffCount > 0 }
        try await supervisor.report(.stopped, detail: nil, for: clone)
        launcher.exit(21)
        return (try await jobs.job(job.id, waiting: .seconds(10)), clone)
    }

    func source() async throws -> MachineConfiguration {
        try await supervisor.createMachine(
            MachineRequest(name: "base", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
    }

    @Test func takesTheWorkspaceOutAfterTheCommand() async throws {
        _ = try await source()
        let (status, clone) = try await run(
            RunRequest(
                source: "base", process: GuestProcessRequest(["make"]),
                workspace: WorkspaceRequest(folder: "/Users/dat/app"), diffOutput: "/Users/dat/out/run.patch"))
        guard case .run(let result) = status.result else {
            Issue.record("\(status)")
            return
        }
        #expect(
            result.workspace?.patchPath == "/Users/dat/out/run.patch" && host[file: "/Users/dat/out/run.patch"] != nil)
        #expect(diffs() == 1, "the stop took no second diff")
        #expect(control.powerOffCount == 1 && control.stopCount == 0, "the run took its diff: turned off at once")
        try await eventually { await store.configurations[clone] == nil }
    }

    @Test func keepsTheCloneWhenTheDiffFails() async throws {
        _ = try await source()
        guest.changes.withLock { $0 = GuestCommandResult(exitCode: 1, standardError: Data("broken".utf8)) }
        let (status, clone) = try await run(
            RunRequest(
                source: "base", process: GuestProcessRequest(["make"]),
                workspace: WorkspaceRequest(folder: "/Users/dat/app")))
        #expect(status.state == .failed)
        let name = try #require(await store.configurations[clone]?.name)
        #expect(status.failure?.description.contains(name) == true, "the error names the clone")
        try await eventually { try await library.machine(named: name).workspace?.outstanding != nil }
    }

    // The run fails, and the clone's stop takes the diff again; once it has, the clone goes.
    @Test func deletesTheCloneWhenItsStopTakesTheDiff() async throws {
        _ = try await source()
        guest.next.withLock { $0 = [GuestCommandResult(exitCode: 1, standardError: Data("broken".utf8))] }
        let (status, clone) = try await run(
            RunRequest(
                source: "base", process: GuestProcessRequest(["make"]),
                workspace: WorkspaceRequest(folder: "/Users/dat/app")))
        #expect(status.state == .failed && diffs() == 2)
        #expect(control.stopCount == 1 && control.powerOffCount == 0, "the guest ran until its stop took the diff")
        try await eventually { await store.configurations[clone] == nil }
    }

    // A clone the run could not discard is the job's last progress, with the agent's words a piece apart (ADR-0102).
    // The host holds the clone, so its stop takes no diff and asks the guest, which refuses in words of its own.
    @Test func aDiscardFailureKeepsTheAgentsWordsApart() async throws {
        _ = try await source()
        control.guest.endless = ["make"]
        control.onStop = { throw ServiceError.guestRequestFailed(HostileGuest.hostile) }
        guest.changes.withLock { $0 = GuestCommandResult(exitCode: 1, standardError: Data("broken".utf8)) }
        let job = try await jobs.startJob(
            .run(
                RunRequest(
                    source: "base", process: GuestProcessRequest(["make"]),
                    workspace: WorkspaceRequest(folder: "/Users/dat/app"))))
        try await eventually { !launcher.launched.isEmpty }
        let clone = try #require(launcher.launched.last)
        _ = try await supervisor.checkIn(clone, worker: 21, control: control)
        try await supervisor.report(.running, detail: nil, for: clone)
        let agent = control.guest
        func program() -> String? { agent.startedProcesses.first { agent.request(of: $0)?.arguments == ["make"] } }
        try await eventually { program() != nil }
        let make = try #require(program())
        let hold = PauseReason.volumeLow(path: "/Users/dat/Library", resumesAt: 6 << 30)
        try await supervisor.report(.paused, detail: hold.description, pauseReason: hold, for: clone)
        control.guest.end(make, exitCode: 0)
        let status = try await jobs.job(job.id, waiting: .seconds(10))

        #expect(status.state == .failed, "\(status)")
        #expect(control.stopCount == 1 && control.powerOffCount == 0, "a hold of the host's: the guest is asked")
        let message = try #require(status.progress?.message, "\(status)")
        guard case .host(let opening)? = message.pieces.first else {
            Issue.record("\(message)")
            return
        }
        #expect(opening.hasPrefix("base-run-") && opening.contains(" could not be stopped and deleted: "))
        let guests = message.pieces.compactMap { if case .guest(let words) = $0 { words } else { nil } }
        #expect(guests.contains { $0.contains("OSMCANARY") }, "\(message)")
        #expect(
            !message.pieces.contains { if case .host(let words) = $0 { words.contains("OSMCANARY") } else { false } })
        #expect(status.steps?.last?.step == .delete && status.steps?.last?.problem != nil, "\(status)")
    }

    @Test func discardsTheWorkspaceWhenCancelled() async throws {
        _ = try await source()
        control.guest.endless = ["make"]
        let (status, clone) = try await run(
            RunRequest(
                source: "base", process: GuestProcessRequest(["make"]),
                workspace: WorkspaceRequest(folder: "/Users/dat/app")),
            cancelling: true)
        #expect(status.state == .cancelled)
        #expect(diffs() == 0)
        try await eventually { await store.configurations[clone] == nil }
    }

    // A clone that failed before it started holds no workspace, so it goes at once.
    @Test func deletesACloneThatNeverStarted() async throws {
        var source = try await source()
        source.cpuCount = 0
        try await store.update(source)
        let job = try await jobs.startJob(
            .run(
                RunRequest(
                    source: "base", process: GuestProcessRequest(["make"]),
                    workspace: WorkspaceRequest(folder: "/Users/dat/app"))))
        let status = try await jobs.job(job.id, waiting: .seconds(10))
        #expect(status.state == .failed && launcher.launched.isEmpty)
        try await eventually { await store.configurations.count == 1 }
    }
}
