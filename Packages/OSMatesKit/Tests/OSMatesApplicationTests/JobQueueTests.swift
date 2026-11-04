import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

@Suite(.timeLimit(.minutes(1))) struct JobQueueTests {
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
                case "tar" where command.arguments.contains("-c"),
                    "osmates-agent" where command.arguments.contains("create"):
                    GuestCommandResult(exitCode: 0, standardOutput: Data("tar of the guest folder".utf8))
                case "false":
                    GuestCommandResult(exitCode: 1, standardError: Data("no".utf8))
                default:
                    GuestCommandResult(exitCode: 0)
                }
            })
        supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: launcher, library: .fake(store: store),
            hostNetwork: FakeHostNetwork(), processes: FakeProcessMonitor(), processIdentifier: 1, version: "1",
            timing: VirtualMachineSupervisor.Timing(
                signInSettle: .milliseconds(100), signInQuiet: .milliseconds(1),
                signInVerification: .milliseconds(500), rejoinGrace: .milliseconds(10),
                signInFocus: .milliseconds(300), signInFocusRound: .milliseconds(20)))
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

    func finished(_ job: JobStatus, in jobs: JobQueue? = nil) async throws -> JobStatus {
        try await (jobs ?? self.jobs).job(job.id, waiting: .seconds(10))
    }

    // Up to 30 seconds, so that a loaded host passes too; the suite's limit ends a wait for what never comes.
    func eventually(_ condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !(try await condition()), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await condition())
    }

    // MARK: - A silent guest agent (ADR-0071)

    // While the agent does not answer, the job says so and waits; it ends with the program's own status, and its
    // progress is what it was before.
    @Test func aJobOutlivesASilentAgent() async throws {
        _ = try await runningMachine()
        control.guest.endless = ["count"]
        let job = try await jobs.startJob(
            .execute(machine: "dev", process: GuestProcessRequest(["count"]), input: nil))
        try await eventually { control.guest.startedProcesses.count == 1 }
        let count = try #require(control.guest.startedProcesses.first)

        control.agentSilence = GuestSilence(
            agentSilentFor: .seconds(41), sinceWrite: .seconds(1), quietFor: .seconds(1), answeredSinceStart: true)
        try await eventually {
            try await jobs.job(job.id, waiting: .zero).progress?.message
                == "Waiting for the guest agent of dev: The guest agent has not answered for 41 seconds; the guest "
                + "wrote to its disks 1 second ago."
        }
        control.guest.end(count, exitCode: 7, output: Data("90\n".utf8))
        control.agentSilence = nil
        let status = try await finished(job)

        #expect(status.state == .succeeded)
        #expect(status.result == .process(GuestProcessState(isRunning: false, exitCode: 7)))
        #expect(status.progress == nil)
        #expect(try await output.read(.standardOutput, of: job.id, at: 0, length: 10) == Data("90\n".utf8))
        #expect(control.guest.signals(of: count).isEmpty)
    }

    // Past ten quiet minutes the job stops following, names the program's PID, and kills nothing.
    @Test func aJobLeavesAStalledProgramRunning() async throws {
        _ = try await runningMachine()
        control.guest.endless = ["dism.exe"]
        let job = try await jobs.startJob(
            .execute(machine: "dev", process: GuestProcessRequest(["dism.exe"]), input: nil))
        try await eventually { control.guest.startedProcesses.count == 1 }
        let dism = try #require(control.guest.startedProcesses.first)

        control.agentSilence = GuestSilence(
            agentSilentFor: .seconds(610), sinceWrite: .seconds(605), quietFor: .seconds(605), answeredSinceStart: true)
        let status = try await finished(job)

        #expect(status.state == .failed)
        let failure = String(describing: status.failure)
        #expect(failure.contains("dism.exe may still run in the guest as PID 1001"), "\(failure)")
        #expect(control.guest.signals(of: dism).isEmpty)
        #expect(control.guest.releasedProcesses.isEmpty)
    }

    @Test func aJobSaysWhyItsProgramWasLost() async throws {
        _ = try await runningMachine()
        control.guest.endless = ["count"]
        let job = try await jobs.startJob(
            .execute(machine: "dev", process: GuestProcessRequest(["count"]), input: nil))
        try await eventually { control.guest.startedProcesses.count == 1 }
        let reason = "The guest restarted at 11:45:02, which ended count (PID 1001)."
        control.agentSilence = GuestSilence(
            agentSilentFor: .seconds(3), sinceWrite: .seconds(1), quietFor: .seconds(1), answeredSinceStart: true)
        try await eventually {
            try await jobs.job(job.id, waiting: .zero).progress?.message.description.hasPrefix(
                "Waiting for the guest agent")
                == true
        }

        control.lostReason = reason
        control.agentSilence = nil
        let status = try await finished(job)

        #expect(status.state == .failed)
        #expect(status.failure?.explanation == ServiceError.guestProcessLost(reason).explanation)
        #expect(status.progress == nil, "the wait for the agent ended with the job")
    }

    // A booted guest whose agent is gone writes to its disks as a booting one does; 90 s after the start the job says
    // what the guest does.
    @Test func anExecJobEndsNinetySecondsAfterTheStartWithoutAnAgent() async throws {
        _ = try await runningMachine()
        control.agentSilence = GuestSilence(
            agentSilentFor: .seconds(95), sinceWrite: .seconds(3), quietFor: .seconds(3), answeredSinceStart: false,
            problem: "Connection reset by peer")
        let job = try await jobs.startJob(
            .execute(machine: "dev", process: GuestProcessRequest(["true"]), input: nil))
        let status = try await finished(job)

        #expect(status.state == .failed)
        let failure = String(describing: status.failure)
        #expect(failure.contains("has not answered since the guest started 1 minute, 35 seconds ago"), "\(failure)")
        #expect(failure.contains("Connection reset by peer"), "\(failure)")
        #expect(control.guest.startedProcesses.isEmpty)
    }

    // An exec job waits for a machine that is still starting, and for its agent, instead of failing at once.
    @Test func anExecJobWaitsForAStartingMachine() async throws {
        let machine = try await supervisor.createMachine(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        _ = try await supervisor.startMachine(named: "dev")
        let job = try await jobs.startJob(
            .execute(machine: "dev", process: GuestProcessRequest(["echo", "up"]), input: nil))
        try await Task.sleep(for: .milliseconds(200))
        #expect(try await jobs.job(job.id, waiting: .zero).state == .running)

        _ = try await supervisor.checkIn(machine.id, worker: 7, control: control)
        try await supervisor.report(.running, detail: nil, for: machine.id)

        #expect(try await finished(job).state == .succeeded)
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
        try await eventually { control.guest.releasedProcesses.count == 1 }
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
        #expect(status.failure == ServiceFailure(explanation: ServiceError.noSuchMachine("nope").explanation))
    }

    @Test func cancelsAJobThatWaits() async throws {
        _ = try await supervisor.createMachine(
            MachineRequest(name: "slow", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        // Its worker never checks in, so the job waits for it to run.
        let job = try await jobs.startJob(.startMachine(name: "slow", readiness: .running, options: StartOptions()))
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
        // A cancel before the start starts nothing.
        try await eventually { control.guest.startedProcesses.count == 1 }
        let sleep = try #require(control.guest.startedProcesses.first)

        try await jobs.cancelJob(job.id)

        #expect(try await finished(job).state == .cancelled)
        try await eventually { control.guest.releasedProcesses.count == 1 }
        #expect(control.guest.signals(of: sleep) == [.kill])
    }

    // The start that went out ends first, so the program it started is killed and released (ADR-0071).
    @Test func cancellingAJobWhileItsProgramStartsKillsIt() async throws {
        _ = try await runningMachine()
        control.guest.endless = ["sleep"]
        control.hang("guest")
        let job = try await jobs.startJob(
            .execute(machine: "dev", process: GuestProcessRequest(["sleep", "300"]), input: nil))
        try await eventually { control.held("guest") == 1 }

        try await jobs.cancelJob(job.id)
        control.answer("guest")

        #expect(try await finished(job).state == .cancelled)
        try await eventually { control.guest.releasedProcesses.count == 1 }
        #expect(control.guest.startedProcesses.count == 1)
        let sleep = try #require(control.guest.startedProcesses.first)
        #expect(control.guest.signals(of: sleep) == [.kill])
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
        #expect(host.fromGuest.isEmpty, "a copy into the guest is not one from it")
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
        #expect(host.fromGuest.isEmpty)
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
        // Both through the calls that quarantine what a guest hands the Mac (ADR-0129).
        #expect(host.fromGuest.map(\.path) == ["/Users/dat/out/syslog", "/Users/dat/logs"])
        #expect(host.fromGuest.map(\.unpacking) == [nil, .tree])
    }

    // A volume that keeps no quarantine refuses what a guest hands it, and the job says why (ADR-0129).
    @Test func aPullWhereNoQuarantineIsKeptFails() async throws {
        _ = try await runningMachine()
        control.guest[file: "/var/log/syslog"] = Data("log".utf8)
        host.keepsNoQuarantine = true

        let status = try await finished(
            jobs.startJob(
                .transfer(
                    FileTransfer(
                        machine: "dev", direction: .pull,
                        paths: FileCopy(host: "/Volumes/stick/syslog", guest: "/var/log/syslog")))))

        #expect(status.state == .failed)
        let failure = String(describing: status.failure)
        #expect(failure.contains("keeps no quarantine"), "\(failure)")
        #expect(host[file: "/Volumes/stick/syslog"] == nil)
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
        guard let id = clone else {
            Issue.record("no clone started: \(try await jobs.job(job.id, waiting: .zero))")
            throw TestFailure()
        }
        _ = try await supervisor.checkIn(id, worker: 21, control: control)
        try await supervisor.report(.running, detail: nil, for: id)
        let status = try await finished(job)

        guard case .run(let run) = status.result else { throw TestFailure() }
        #expect(run.exit.exitCode == 0)
        #expect(run.clone.hasPrefix("base-run-"))
        #expect(run.copiedOut.first?.verification.status == .verified)
        #expect(control.guest[file: "/tmp/input.txt"] == Data("in".utf8))
        #expect(host[file: "/Users/dat/result.txt"] == Data("out".utf8))
        #expect(host.fromGuest.map(\.path) == ["/Users/dat/result.txt"], "copied out through the quarantining call")
        #expect(try await output.read(.standardOutput, of: job.id, at: 0, length: 10) == Data("ran".utf8))
        // The clone is stopped and, being ephemeral, deleted once its worker says so and ends.
        #expect(control.stopCount > 0)
        try await supervisor.report(.stopped, detail: nil, for: id)
        launcher.exit(21)
        for _ in 0..<100 where await store.configurations[id] != nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await store.configurations[id] == nil)
        #expect(await store.configurations[source.id] != nil)
    }

    // An agent reads the clone's egress log by its identifier once the clone is gone (ADR-0086).
    @Test func aRunNamesItsClonesIdentifier() async throws {
        let source = try await source(.linux)
        let status = try await run(RunRequest(source: "base", process: GuestProcessRequest(["true"])), from: source)

        guard case .run(let run) = status.result else { throw TestFailure() }
        #expect(run.machine != source.id)
        #expect(run.machine == launcher.launched.first { $0 != source.id })
    }

    // Windows needs 4 GiB, which a clone checks (ADR-0079).
    func source(_ system: GuestOperatingSystem, password: String? = "secret") async throws -> MachineConfiguration {
        var source = try await supervisor.createMachine(
            MachineRequest(name: "base", image: "debian-13", cpuCount: 2, memorySize: 4 << 30, diskSize: 8 << 30))
        source.operatingSystem = system
        source.processor = ProcessorModel.standard(for: source.engine)
        source.display = DisplaySpec(width: 1024, height: 768)
        try await store.update(source)
        if system != .linux, let password {
            try await supervisor.setPassword(password, of: "base")
        }
        return source
    }

    func run(_ request: RunRequest, from source: MachineConfiguration, in jobs: JobQueue? = nil) async throws
        -> JobStatus
    {
        let jobs = jobs ?? self.jobs
        let job = try await jobs.startJob(.run(request))
        var clone: VirtualMachineID?
        for _ in 0..<500 {
            clone = launcher.launched.first { $0 != source.id }
            if clone != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard let id = clone else {
            Issue.record("no clone started: \(try await jobs.job(job.id, waiting: .zero))")
            throw TestFailure()
        }
        _ = try await supervisor.checkIn(id, worker: 21, control: control)
        try await supervisor.report(.running, detail: nil, for: id)
        let status = try await finished(job, in: jobs)
        try await supervisor.report(.stopped, detail: nil, for: id)
        launcher.exit(21)
        for _ in 0..<100 where await store.configurations[id] != nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await store.configurations[id] == nil, "the clone is deleted")
        return status
    }

    // The guest signs in once the password is typed, as the login screen does.
    func signsIn(with password: String) -> Task<Void, Never> {
        control.guest.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)
        return Task {
            for _ in 0..<500 where !control.performed.contains(.type(password)) {
                try? await Task.sleep(for: .milliseconds(10))
            }
            if control.performed.contains(.type(password)) {
                control.guest.session = GuestSessionState(isGraphical: true, user: "dat", isLocked: false)
            }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func runsOnTheDesktopOfAThrowawayClone() async throws {
        let source = try await source(.macOS)
        host[file: "/Users/dat/input.txt"] = Data("in".utf8)
        let signingIn = signsIn(with: "secret")
        defer { signingIn.cancel() }
        let request = RunRequest(
            source: "base", process: GuestProcessRequest(["open", "-a", "TextEdit"], runsOnDesktop: true),
            copiesIn: [FileCopy(host: "/Users/dat/input.txt", guest: "/tmp/input.txt")])

        let status = try await run(request, from: source)

        #expect(status.state == .succeeded, "\(String(describing: status.failure))")
        #expect(control.performed.contains(.type("secret")))
        #expect(control.guest.commands.last?.runsOnDesktop == true)
        #expect(control.guest.owner(of: "/tmp/input.txt") == "dat")
    }

    // A clone that sets up its new devices shows no login screen at first, and its agent may go away as it restarts.
    @Test(.timeLimit(.minutes(1)))
    func waitsForTheLoginScreenOfAThrowawayClone() async throws {
        let source = try await source(.windows)
        control.guest.session = GuestSessionState(isGraphical: true)
        let showing = Task {
            try? await Task.sleep(for: .milliseconds(700))
            #expect(!control.performed.contains(.type("secret")), "typed before the login screen showed")
            control.guest.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)
            for _ in 0..<500 where !control.performed.contains(.type("secret")) {
                try? await Task.sleep(for: .milliseconds(10))
            }
            control.guest.session = GuestSessionState(isGraphical: true, user: "dat", isLocked: false)
        }
        defer { showing.cancel() }

        let status = try await run(
            RunRequest(source: "base", process: GuestProcessRequest(["winver.exe"], runsOnDesktop: true)),
            from: source)

        #expect(status.state == .succeeded, "\(String(describing: status.failure))")
        #expect(control.performed.contains(.type("secret")))
        #expect(control.guest.commands.last?.runsOnDesktop == true)
    }

    func typed(_ text: String) -> Int {
        control.performed.filter { $0 == .type(text) }.count
    }

    // The retried sign-in types again, replacing what the box held (ADR-0145).
    @Test(.timeLimit(.minutes(1)))
    func signsInAgainAfterASignInThatSawNobody() async throws {
        let source = try await source(.windows)
        control.guest.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)
        let signingIn = Task {
            for _ in 0..<1000 where typed("secret") < 2 {
                try? await Task.sleep(for: .milliseconds(10))
            }
            if typed("secret") == 2 {
                control.guest.session = GuestSessionState(isGraphical: true, user: "dat", isLocked: false)
            }
        }
        defer { signingIn.cancel() }

        let status = try await run(
            RunRequest(source: "base", process: GuestProcessRequest(["winver.exe"], runsOnDesktop: true)),
            from: source)

        #expect(status.state == .succeeded, "\(String(describing: status.failure))")
        #expect(typed("secret") == 2)
        #expect(control.guest.commands.last?.runsOnDesktop == true)
    }

    // After a refused password LogonUI's OK keeps the keyboard, so the password is typed once, not at every attempt.
    @Test(.timeLimit(.minutes(1)))
    func failsADesktopRunThatCannotSignIn() async throws {
        let source = try await source(.windows)
        control.guest.setLoginFocus([.passwordBox, .otherControl])
        let signingIn = signsIn(with: "another password")
        defer { signingIn.cancel() }

        let status = try await run(
            RunRequest(source: "base", process: GuestProcessRequest(["winver.exe"], runsOnDesktop: true)),
            from: source)

        #expect(status.state == .failed)
        let failure = String(describing: status.failure)
        #expect(failure.contains("could not be signed in") && failure.contains("another control"), "\(failure)")
        #expect(typed("secret") == 1)
        #expect(control.guest.commands.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func failsADesktopRunWhosePasswordBoxNeverHasTheKeyboard() async throws {
        let source = try await source(.windows)
        control.guest.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)
        control.guest.setLoginFocus([.nothing])

        let status = try await run(
            RunRequest(source: "base", process: GuestProcessRequest(["winver.exe"], runsOnDesktop: true)),
            from: source)

        #expect(status.state == .failed)
        let failure = String(describing: status.failure)
        #expect(failure.contains("could not be signed in") && failure.contains("Nothing was typed"), "\(failure)")
        #expect(typed("secret") == 0)
        #expect(control.guest.commands.isEmpty)
    }

    // A source without a stored password fails the run naming the source, not the clone it points at.
    @Test(.timeLimit(.minutes(1)))
    func failsADesktopRunWithoutAPassword() async throws {
        let source = try await source(.windows, password: nil)
        control.guest.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)

        let status = try await run(
            RunRequest(source: "base", process: GuestProcessRequest(["winver.exe"], runsOnDesktop: true)),
            from: source)

        #expect(status.state == .failed)
        let failure = String(describing: status.failure)
        #expect(failure.contains("base cannot run a program on the desktop"), "\(failure)")
        #expect(failure.contains("OSMates has no password for base"), "\(failure)")
        #expect(status.failure?.explanation.actions == [.setPassword(machine: "base")], "\(failure)")
        #expect(!failure.contains("-run-"), "\(failure)")
        #expect(control.guest.commands.isEmpty)
    }

    // Windows takes no owner for a file; a run without the desktop types nothing.
    @Test(.timeLimit(.minutes(1)), arguments: [GuestOperatingSystem.windows, .linux])
    func copiesInAsTheAccountTheProgramRunsAs(system: GuestOperatingSystem) async throws {
        let source = try await source(system)
        host[file: "/Users/dat/input.txt"] = Data("in".utf8)
        control.guest.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)
        let request = RunRequest(
            source: "base", process: GuestProcessRequest(["id"], user: "dat"),
            copiesIn: [FileCopy(host: "/Users/dat/input.txt", guest: "/tmp/input.txt")])

        let status = try await run(request, from: source)

        #expect(status.state == .succeeded, "\(String(describing: status.failure))")
        #expect(control.guest.owner(of: "/tmp/input.txt") == (system == .windows ? nil : "dat"))
        #expect(control.performed.isEmpty)
    }
    // A clone that boots slowly is waited for while it writes to its disks, past its start timeout (ADR-0071).
    @Test func waitsForAnAgentWhileTheCloneBoots() async throws {
        let source = try await source(.linux)
        let jobs = JobQueue(service: supervisor, output: output, host: host, startTimeout: .milliseconds(300))
        control.agentSilence = GuestSilence(
            agentSilentFor: .seconds(90), sinceWrite: .milliseconds(100), quietFor: .milliseconds(100),
            answeredSinceStart: false)
        let answers = Task {
            try await Task.sleep(for: .seconds(1))
            control.agentSilence = nil
        }
        defer { answers.cancel() }

        let status = try await run(
            RunRequest(source: "base", process: GuestProcessRequest(["echo", "ran"])), from: source, in: jobs)

        #expect(status.state == .succeeded, "\(String(describing: status.failure))")
    }

    @Test func aCloneThatWritesNothingFailsAtItsStartTimeout() async throws {
        let source = try await source(.linux)
        let jobs = JobQueue(service: supervisor, output: output, host: host, startTimeout: .milliseconds(300))
        control.agentSilence = GuestSilence(
            agentSilentFor: .seconds(1), quietFor: .seconds(1), answeredSinceStart: false,
            problem: "nothing listens on the agent's port")

        let status = try await run(
            RunRequest(source: "base", process: GuestProcessRequest(["echo", "ran"])), from: source, in: jobs)

        #expect(status.state == .failed)
        let failure = String(describing: status.failure)
        #expect(failure.contains("Nothing answered in the guest. The guest agent has not answered since"), "\(failure)")
        #expect(failure.contains("nothing listens on the agent's port"), "\(failure)")
    }
    // A Windows clone that sets itself up shows no login screen for minutes while it writes to its disks; only the
    // time it writes nothing counts toward its start timeout.
    @Test func settlesWhileTheGuestWrites() async throws {
        let source = try await source(.windows)
        let jobs = JobQueue(service: supervisor, output: output, host: host, startTimeout: .milliseconds(300))
        control.guest.session = GuestSessionState(isGraphical: true)
        control.sinceWrite = .milliseconds(100)
        let showing = Task {
            try? await Task.sleep(for: .seconds(1))
            control.sinceWrite = nil
            control.guest.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)
            for _ in 0..<500 where !control.performed.contains(.type("secret")) {
                try? await Task.sleep(for: .milliseconds(10))
            }
            control.guest.session = GuestSessionState(isGraphical: true, user: "dat", isLocked: false)
        }
        defer { showing.cancel() }

        let status = try await run(
            RunRequest(source: "base", process: GuestProcessRequest(["winver.exe"], runsOnDesktop: true)),
            from: source, in: jobs)

        #expect(status.state == .succeeded, "\(String(describing: status.failure))")
    }

    // The worker refuses the wait for the agent while the host holds the clone (ADR-0073 point 2).
    @Test func aHoldOfTheHostsEndsTheSettleAtOnce() async throws {
        let source = try await source(.windows)
        let jobs = JobQueue(service: supervisor, output: output, host: host, startTimeout: .seconds(2))
        control.guest.session = GuestSessionState(isGraphical: true)
        let reason = PauseReason.volumeLow(path: "/Volumes/Low/disk.img", resumesAt: 6 << 30).description
        let holding = Task {
            for _ in 0..<500 where !control.guest.answered.contains("guest/info") {
                try? await Task.sleep(for: .milliseconds(10))
            }
            control.agentWaitRefusal = .machinePaused(VirtualMachineID(), reason)
        }
        defer { holding.cancel() }

        let status = try await run(
            RunRequest(source: "base", process: GuestProcessRequest(["winver.exe"], runsOnDesktop: true)),
            from: source, in: jobs)

        #expect(status.state == .failed)
        let failure = String(describing: status.failure)
        #expect(failure.contains(reason) && !failure.contains("did not settle"), "\(failure)")
        #expect(control.guest.commands.isEmpty)
    }
}
