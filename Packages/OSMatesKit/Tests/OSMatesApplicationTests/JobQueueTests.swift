import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

@Suite struct JobQueueTests {
    let launcher = FakeWorkerLauncher()
    let store = FakeMachineStore()
    let output = FakeJobOutputStore()
    let host = FakeHostFileSystem()
    let control: FakeMachineControl
    let supervisor: VirtualMachineSupervisor
    let jobs: JobQueue

    init() {
        control = FakeMachineControl(
            guest: FakeGuestAgent { command in
                switch command.arguments.first {
                case "echo":
                    GuestCommandResult(
                        exitCode: 0, standardOutput: Data(command.arguments.dropFirst().joined(separator: " ").utf8))
                case "cat":
                    GuestCommandResult(exitCode: 0, standardOutput: command.standardInput ?? Data())
                case "tar" where command.arguments.contains("-c"):
                    GuestCommandResult(exitCode: 0, standardOutput: Data("tar of the guest folder".utf8))
                case "false":
                    GuestCommandResult(exitCode: 1, standardError: Data("no".utf8))
                default:
                    GuestCommandResult(exitCode: 0)
                }
            })
        supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: launcher, library: .fake(store: store),
            processes: FakeProcessMonitor(), processIdentifier: 1, version: "1",
            timing: VirtualMachineSupervisor.Timing(rejoinGrace: .milliseconds(10)))
        jobs = JobQueue(service: supervisor, output: output, host: host, startTimeout: .seconds(5))
    }

    func runningMachine(_ name: String = "dev") async throws -> MachineConfiguration {
        let machine = try await supervisor.createMachine(
            MachineRequest(name: name, image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        _ = try await supervisor.startMachine(named: name)
        _ = try await supervisor.checkIn(machine.id, worker: 7, control: control)
        try await supervisor.report(.running, detail: nil, for: machine.id)
        return machine
    }

    func finished(_ job: JobStatus) async throws -> JobStatus {
        try await jobs.job(job.id, waiting: .seconds(10))
    }

    @Test func runsAProgramAndKeepsItsOutput() async throws {
        _ = try await runningMachine()

        let job = try await jobs.startJob(
            .execute(machine: "dev", process: GuestProcessRequest(["echo", "hello", "jobs"]), input: nil))
        let status = try await finished(job)

        #expect(status.state == .succeeded)
        #expect(status.result == .process(GuestProcessState(isRunning: false, exitCode: 0)))
        #expect(status.summary == "Run echo hello jobs in dev")
        #expect(status.output[.standardOutput] == 10)
        let whole = try await jobs.jobOutput(job.id, stream: .standardOutput, at: 0, length: 100, waiting: .zero)
        #expect(whole == GuestOutputChunk(data: Data("hello jobs".utf8), offset: 0, isEnd: true))
        // Any offset can be read again.
        let tail = try await jobs.jobOutput(job.id, stream: .standardOutput, at: 6, length: 100, waiting: .zero)
        #expect(tail.data == Data("jobs".utf8) && tail.isEnd)
        await #expect(throws: ServiceError.self) {
            try await jobs.jobOutput(job.id, stream: .standardOutput, at: 11, length: 1, waiting: .zero)
        }
        #expect(control.guest.releasedProcesses.count == 1)
    }

    @Test func feedsTheProgramsInput() async throws {
        _ = try await runningMachine()

        let job = try await jobs.startJob(
            .execute(machine: "dev", process: GuestProcessRequest(["cat"], takesInput: true), input: Data("piped".utf8))
        )
        _ = try await finished(job)

        #expect(try await output.read(.standardOutput, of: job.id, at: 0, length: 10) == Data("piped".utf8))
    }

    @Test func failsAJobWhoseMachineIsNotRunning() async throws {
        let job = try await jobs.startJob(.execute(machine: "nope", process: GuestProcessRequest(["true"]), input: nil))
        let status = try await finished(job)

        #expect(status.state == .failed)
        #expect(status.failure == ServiceFailure(String(describing: ServiceError.noSuchMachine("nope"))))
    }

    @Test func cancelsAJobThatWaits() async throws {
        _ = try await supervisor.createMachine(
            MachineRequest(name: "slow", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        // Its worker never checks in, so the job waits for it to run.
        let job = try await jobs.startJob(.startMachine(name: "slow", readiness: .running))
        #expect(try await jobs.job(job.id, waiting: .milliseconds(100)).state == .running)

        try await jobs.cancelJob(job.id)

        #expect(try await finished(job).state == .cancelled)
        #expect(try await jobs.jobs().map(\.id) == [job.id])
        await #expect(throws: ServiceError.noSuchJob("job-000000000000")) {
            try await jobs.job(JobID("job-000000000000")!, waiting: .zero)
        }
    }

    @Test func cancellingAJobKillsItsProgram() async throws {
        _ = try await runningMachine()
        control.guest.endless = ["sleep"]
        let job = try await jobs.startJob(
            .execute(machine: "dev", process: GuestProcessRequest(["sleep", "300"]), input: nil))
        #expect(try await jobs.job(job.id, waiting: .milliseconds(100)).state == .running)

        try await jobs.cancelJob(job.id)

        #expect(try await finished(job).state == .cancelled)
        #expect(control.guest.releasedProcesses.count == 1)
    }

    @Test func closesTheInputOfAProgramThatReadsItWithoutAny() async throws {
        _ = try await runningMachine()

        let job = try await jobs.startJob(
            .execute(machine: "dev", process: GuestProcessRequest(["cat"], takesInput: true), input: nil))

        #expect(try await finished(job).state == .succeeded)
    }

    @Test func refusesLongWaits() async throws {
        let job = try await jobs.startJob(.execute(machine: "nope", process: GuestProcessRequest(["true"]), input: nil))

        await #expect(throws: ServiceError.self) { try await jobs.job(job.id, waiting: .seconds(31)) }
    }

    // MARK: - Transfers

    @Test func pushesAFileIntoAFolderAndVerifiesIt() async throws {
        _ = try await runningMachine()
        host[file: "/Users/dat/notes.txt"] = Data("notes".utf8)
        control.guest[file: "/home/dat/.profile"] = Data()

        let job = try await jobs.startJob(
            .transfer(
                FileTransfer(
                    machine: "dev", direction: .push, paths: FileCopy(host: "/Users/dat/notes.txt", guest: "/home/dat"))
            ))
        let status = try await finished(job)

        guard case .transfer(let result) = status.result else { throw TestFailure() }
        #expect(result.destination == "/home/dat/notes.txt" && result.bytes == 5)
        #expect(result.verification.status == .verified)
        #expect(control.guest[file: "/home/dat/notes.txt"] == Data("notes".utf8))
        #expect(status.progress?.fraction == 1)
    }

    @Test func pushesAFolderThroughTheGuestsTar() async throws {
        _ = try await runningMachine()
        host.addFolder("/Users/dat/project")
        control.guest[file: "/home/dat/.profile"] = Data()

        let job = try await jobs.startJob(
            .transfer(
                FileTransfer(
                    machine: "dev", direction: .push, paths: FileCopy(host: "/Users/dat/project", guest: "/home/dat/"),
                    owner: "dat")))
        let status = try await finished(job)

        guard case .transfer(let result) = status.result else { throw TestFailure() }
        #expect(result.destination == "/home/dat/project")
        let tar = try #require(control.guest.commands.last)
        #expect(tar.arguments == ["tar", "-x", "-f", "-", "-C", "/home/dat", "--no-same-owner"])
        #expect(tar.user == "dat")
        #expect(tar.standardInput == Data("tar of /Users/dat/project as project".utf8))
    }

    @Test func pullsAFileAndAFolder() async throws {
        _ = try await runningMachine()
        control.guest[file: "/var/log/syslog"] = Data("log".utf8)
        host.addFolder("/Users/dat/out")

        let file = try await finished(
            jobs.startJob(
                .transfer(
                    FileTransfer(
                        machine: "dev", direction: .pull,
                        paths: FileCopy(host: "/Users/dat/out", guest: "/var/log/syslog")))))
        let folder = try await finished(
            jobs.startJob(
                .transfer(
                    FileTransfer(
                        machine: "dev", direction: .pull, paths: FileCopy(host: "/Users/dat/logs", guest: "/var/log"))))
        )

        guard case .transfer(let copied) = file.result else { throw TestFailure() }
        #expect(copied.verification.status == .verified)
        #expect(host[file: "/Users/dat/out/syslog"] == Data("log".utf8))
        #expect(folder.state == .succeeded)
        #expect(host.extracted(into: "/Users/dat/logs") == Data("tar of the guest folder".utf8))
        #expect(control.guest.commands.last?.arguments == ["tar", "-c", "-f", "-", "-C", "/var/log", "."])
    }

    // MARK: - Disposable runs

    @Test func runsInAThrowawayCloneAndDeletesIt() async throws {
        let source = try await supervisor.createMachine(
            MachineRequest(name: "base", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        host[file: "/Users/dat/input.txt"] = Data("in".utf8)
        control.guest[file: "/tmp/result.txt"] = Data("out".utf8)
        let request = RunRequest(
            source: "base", process: GuestProcessRequest(["echo", "ran"]),
            copiesIn: [FileCopy(host: "/Users/dat/input.txt", guest: "/tmp/input.txt")],
            copiesOut: [FileCopy(host: "/Users/dat/result.txt", guest: "/tmp/result.txt")])

        let job = try await jobs.startJob(.run(request))
        // The clone's worker checks in once it is launched.
        var clone: VirtualMachineID?
        for _ in 0..<500 {
            clone = launcher.launched.first { $0 != source.id }
            if clone != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let id = try #require(clone)
        _ = try await supervisor.checkIn(id, worker: 21, control: control)
        try await supervisor.report(.running, detail: nil, for: id)
        let status = try await finished(job)

        guard case .run(let run) = status.result else { throw TestFailure() }
        #expect(run.exit.exitCode == 0)
        #expect(run.clone.hasPrefix("base-run-"))
        #expect(run.copiedOut.first?.verification.status == .verified)
        #expect(control.guest[file: "/tmp/input.txt"] == Data("in".utf8))
        #expect(host[file: "/Users/dat/result.txt"] == Data("out".utf8))
        #expect(try await output.read(.standardOutput, of: job.id, at: 0, length: 10) == Data("ran".utf8))
        // The clone is stopped and, being ephemeral, deleted once its worker says so.
        #expect(launcher.terminated.contains(21))
        try await supervisor.report(.stopped, detail: nil, for: id)
        for _ in 0..<100 where await store.configurations[id] != nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await store.configurations[id] == nil)
        #expect(await store.configurations[source.id] != nil)
    }
}
