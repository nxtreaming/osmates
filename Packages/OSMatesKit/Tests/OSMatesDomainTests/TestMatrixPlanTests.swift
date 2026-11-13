import Foundation
import OSMatesDomain
import Testing

// ADR-0185: what a matrix runs on each machine, how many run at once, and what each step came to.
@Suite struct TestMatrixPlanTests {
    static func entry(_ name: String, _ system: GuestOperatingSystem, gib: UInt64 = 4) -> MatrixEntry {
        MatrixEntry(
            machine: name, operatingSystem: system, memorySize: gib << 30,
            run: RunRequest(source: name, process: GuestProcessRequest(["true"]), queue: true))
    }

    // MARK: - Limits

    @Test func runsTwoMacOSMachinesAtOnce() {
        let limits = MatrixLimits()
        let running = [Self.entry("mac-1", .macOS), Self.entry("mac-2", .macOS)]
        #expect(!limits.admits(Self.entry("mac-3", .macOS), besides: running))
        #expect(limits.admits(Self.entry("ubuntu", .linux), besides: running))
        #expect(limits.admits(Self.entry("mac-3", .macOS), besides: [running[0]]))
    }

    // A macOS machine that waits for a place holds back no Linux machine behind it.
    @Test func aWaitingMachineHoldsBackNoneBehindIt() {
        let limits = MatrixLimits()
        let running = [Self.entry("mac-1", .macOS), Self.entry("mac-2", .macOS)]
        let waiting = [Self.entry("mac-3", .macOS), Self.entry("fedora", .linux)]
        #expect(limits.next(of: waiting, besides: running) == 1)
        #expect(limits.next(of: [waiting[0]], besides: running) == nil)
    }

    // The memory the Mac keeps, 4 GiB, and the machines that ran when the matrix began come off its memory.
    @Test func keepsTheMemoryTheMacNeeds() {
        let limits = MatrixLimits(parallel: nil, host: 32 << 30, inUse: 8 << 30)
        #expect(limits.memory == 20 << 30)
        let running = [Self.entry("a", .linux, gib: 8), Self.entry("b", .linux, gib: 8)]
        #expect(limits.admits(Self.entry("c", .linux, gib: 4), besides: running))
        #expect(!limits.admits(Self.entry("c", .linux, gib: 5), besides: running))
        #expect(MatrixLimits(parallel: nil, host: 16 << 30, inUse: 40 << 30).memory == 0)
        #expect(MatrixLimits(parallel: nil, host: 2 << 30, inUse: 0).memory == 0)
    }

    // With none of its clones running, a matrix starts its next whatever its size, so it never waits for nothing.
    @Test func theFirstCloneStartsWhateverItsSize() {
        let limits = MatrixLimits(parallel: 1, host: 8 << 30, inUse: 8 << 30)
        #expect(limits.admits(Self.entry("big", .windows, gib: 16), besides: []))
        #expect(!limits.admits(Self.entry("small", .linux, gib: 1), besides: [Self.entry("big", .windows, gib: 16)]))
    }

    @Test func takesAtMostTheCapAsked() {
        let limits = MatrixLimits(parallel: 2)
        let running = [Self.entry("a", .linux), Self.entry("b", .linux)]
        #expect(!limits.admits(Self.entry("c", .linux), besides: running))
        #expect(limits.admits(Self.entry("c", .linux), besides: [running[0]]))
    }

    // A trajectory run's clones of one machine, by the same rule; at least one.
    @Test func countsClonesOfOneMachineThatRunAtOnce() {
        let mac = MatrixLimits(parallel: nil, host: 24 << 30, inUse: 0)
        #expect(mac.memory == 20 << 30)
        #expect(mac.concurrent(8, system: .linux, memorySize: 4 << 30) == 5)
        #expect(mac.concurrent(3, system: .linux, memorySize: 4 << 30) == 3)
        #expect(mac.concurrent(8, system: .macOS, memorySize: 4 << 30) == 2)
        #expect(mac.concurrent(8, system: .windows, memorySize: 64 << 30) == 1)
        #expect(MatrixLimits(parallel: 2).concurrent(8, system: .linux, memorySize: 1 << 30) == 2)
        #expect(MatrixLimits(parallel: nil, host: 2 << 30, inUse: 0).concurrent(4, system: .linux, memorySize: 1) == 1)
        #expect(MatrixLimits().concurrent(4, system: .linux, memorySize: 0) == 4)
        #expect(MatrixLimits(memory: 1 << 40).concurrent(4, system: .linux, memorySize: .max) == 1)
        #expect(MatrixLimits().concurrent(0, system: .linux, memorySize: 1) == 1)
    }

    // MARK: - Each machine's run

    @Test func runsTheScriptForEachSystem() throws {
        let request = MatrixRequest(
            machines: ["win11", "ubuntu"], process: GuestProcessRequest([], timeout: .seconds(600)),
            scripts: [MatrixScript(path: "/Users/dat/t/test.sh"), MatrixScript(path: "/Users/dat/t/test.PS1")],
            copiesIn: [MatrixCopy(local: "/Users/dat/t/data"), MatrixCopy(local: "/Users/dat/t/x", guest: "/opt/x")],
            copiesOut: ["/tmp/results.xml", #"C:\out\log.txt"#, "report.txt"], folder: "/Users/dat/m")

        let linux = try #require(request.run(of: "ubuntu", system: .linux))
        #expect(linux.source == "ubuntu")
        #expect(linux.queue)
        #expect(linux.process.arguments == ["/bin/sh", "/tmp/test.sh"])
        #expect(linux.process.workingDirectory == "/tmp")
        #expect(linux.process.timeout == .seconds(600))
        #expect(
            linux.copiesIn == [
                FileCopy(host: "/Users/dat/t/test.sh", guest: "/tmp/"),
                FileCopy(host: "/Users/dat/t/data", guest: "/tmp/"),
                FileCopy(host: "/Users/dat/t/x", guest: "/opt/x"),
            ])
        #expect(
            linux.copiesOut == [
                FileCopy(host: "/Users/dat/m/ubuntu/artifacts/results.xml", guest: "/tmp/results.xml"),
                FileCopy(host: "/Users/dat/m/ubuntu/artifacts/log.txt", guest: #"C:\out\log.txt"#),
                FileCopy(host: "/Users/dat/m/ubuntu/artifacts/report.txt", guest: "/tmp/report.txt"),
            ])

        let windows = try #require(request.run(of: "win11", system: .windows))
        #expect(
            windows.process.arguments == [
                "powershell.exe", "-NoLogo", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "RemoteSigned",
                "-File", #"C:\Users\Public\test.PS1"#,
            ])
        #expect(windows.process.workingDirectory == #"C:\Users\Public"#)
        #expect(windows.copiesIn.first == FileCopy(host: "/Users/dat/t/test.PS1", guest: #"C:\Users\Public\"#))
        #expect(
            windows.copiesOut.last
                == FileCopy(host: "/Users/dat/m/win11/artifacts/report.txt", guest: #"C:\Users\Public\report.txt"#))
    }

    @Test func runsACommandScriptWithCmd() {
        let script = MatrixScript(path: "/Users/dat/build.cmd")
        #expect(script.systems == .windows)
        #expect(script.arguments(on: .windows) == ["cmd.exe", "/d", "/c", #"C:\Users\Public\build.cmd"#])
        #expect(MatrixScript(path: "/Users/dat/run").systems == .unix)
    }

    @Test func aMachineWithoutAScriptForItsSystemHasNoRun() {
        let request = MatrixRequest(
            machines: ["win11"], process: GuestProcessRequest([]), scripts: [MatrixScript(path: "/t/test.sh")],
            folder: "/m")
        #expect(request.run(of: "win11", system: .windows) == nil)
        #expect(request.run(of: "macos", system: .macOS) != nil)
    }

    @Test func aProgramRunsAsGivenOnEverySystem() throws {
        let request = MatrixRequest(
            machines: ["a"], process: GuestProcessRequest(["hostname"], workingDirectory: nil), folder: "/m")
        let run = try #require(request.run(of: "a", system: .windows))
        #expect(run.process.arguments == ["hostname"])
        #expect(run.process.workingDirectory == nil)
    }

    // MARK: - Steps

    static let start = Date(timeIntervalSince1970: 1_800_000_000)

    static func status(_ state: JobState, _ steps: [(RunStep, Double)], problem: String? = nil) -> JobStatus {
        var log: [JobStep] = []
        var at = start
        for (step, seconds) in steps {
            log.append(JobStep(step, started: at, ended: at.addingTimeInterval(seconds)))
            at = at.addingTimeInterval(seconds)
        }
        if let problem, !log.isEmpty {
            log[log.count - 1].problem = problem
        }
        var status = JobStatus(id: JobID(), kind: .run, summary: "Run", machine: "a", state: state, steps: log)
        if state == .failed {
            status.failure = ServiceFailure(explanation: Explanation(problem: "The clone did not start."))
        }
        return status
    }

    @Test func aRunThatEndedHasEachStepPassed() {
        let planned: [RunStep] = [.clone, .start, .copyIn, .program, .delete]
        let results = MatrixSteps.results(
            of: Self.status(.succeeded, [(.clone, 1), (.start, 20), (.copyIn, 2), (.program, 30), (.delete, 3)]),
            planned: planned, exit: GuestProcessState(isRunning: false, exitCode: 0), endedAt: Self.start)
        #expect(results.map(\.step) == planned)
        #expect(results.allSatisfy { $0.outcome == .passed })
        #expect(results.map(\.elapsed) == [1000, 20_000, 2000, 30_000, 3000].map { Milliseconds($0) })
    }

    @Test func aProgramThatExitedOtherwiseFailsItsStep() {
        let results = MatrixSteps.results(
            of: Self.status(.succeeded, [(.clone, 1), (.start, 1), (.program, 1), (.delete, 1)]),
            planned: [.clone, .start, .program, .delete], exit: GuestProcessState(isRunning: false, exitCode: 3),
            endedAt: Self.start)
        #expect(results.map(\.outcome) == [.passed, .passed, .failed, .passed])
        #expect(results[2].problem == "The program exited 3.")
    }

    // The step the run stopped in has its error; the steps it did not reach are skipped; the clone still went.
    @Test func aFailedRunErrsAtItsStepAndSkipsTheRest() {
        let results = MatrixSteps.results(
            of: Self.status(.failed, [(.clone, 1), (.start, 180), (.delete, 2)]),
            planned: [.clone, .start, .copyIn, .program, .copyOut, .delete], exit: nil, endedAt: Self.start)
        #expect(results.map(\.step) == [.clone, .start, .copyIn, .program, .copyOut, .delete])
        #expect(results.map(\.outcome) == [.passed, .error, .skipped, .skipped, .skipped, .passed])
        #expect(results[1].problem == "The clone did not start.")
        #expect(results[2].problem == "Not run: the run stopped at start.")
    }

    @Test func aCancelledRunSaysSo() {
        let results = MatrixSteps.results(
            of: Self.status(.cancelled, [(.clone, 1), (.start, 1), (.program, 5), (.delete, 2)]),
            planned: [.clone, .start, .program, .delete], exit: nil, endedAt: Self.start)
        #expect(results.map(\.outcome) == [.passed, .passed, .error, .passed])
        #expect(results[2].problem == "The run was cancelled.")
    }

    @Test func aCloneThatStayedFailsTheDeleteStep() {
        let results = MatrixSteps.results(
            of: Self.status(
                .succeeded, [(.clone, 1), (.start, 1), (.program, 1), (.delete, 1)],
                problem: "a-run-1 could not be stopped and deleted: it did not stop."),
            planned: [.clone, .start, .program, .delete], exit: GuestProcessState(isRunning: false, exitCode: 0),
            endedAt: Self.start)
        #expect(results.last?.outcome == .failed)
        #expect(results.last?.problem == "a-run-1 could not be stopped and deleted: it did not stop.")
    }

    @Test func aRunWithoutAJobHasItsFirstStepErr() {
        let failure = ServiceFailure(explanation: Explanation(problem: "No machine is named a."))
        let results = MatrixSteps.notStarted(planned: [.clone, .start, .program, .delete], failure: failure)
        #expect(results.map(\.outcome) == [.error, .skipped, .skipped, .skipped])
        #expect(
            MatrixSteps.notStarted(planned: [.clone, .program], failure: nil).map(\.outcome) == [.skipped, .skipped])
    }

    @Test func plansTheStepsOfARequest() {
        let bare = RunRequest(source: "a", process: GuestProcessRequest(["true"]))
        #expect(RunStep.planned(for: bare) == [.clone, .start, .program, .delete])
        let full = RunRequest(
            source: "a", process: GuestProcessRequest(["true"]), copiesIn: [FileCopy(host: "/x", guest: "/x")],
            copiesOut: [FileCopy(host: "/y", guest: "/y")], workspace: WorkspaceRequest(folder: "/w"))
        #expect(
            RunStep.planned(for: full) == [.clone, .start, .workspace, .copyIn, .program, .copyOut, .diff, .delete])
    }

    @Test func aMatrixPassesOnlyWhenEveryMachineDid() {
        func machine(_ outcome: MatrixOutcome) -> MatrixMachineResult {
            MatrixMachineResult(machine: "a", operatingSystem: .linux, outcome: outcome)
        }
        #expect(MatrixResult.outcome(of: [machine(.passed), machine(.passed)]) == .passed)
        #expect(MatrixResult.outcome(of: [machine(.passed), machine(.failed)]) == .failed)
        #expect(MatrixResult.outcome(of: [machine(.failed), machine(.error)]) == .error)
        #expect(MatrixResult.outcome(of: [machine(.error), machine(.cancelled)]) == .cancelled)
    }
}
