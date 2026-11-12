import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Synchronization
import Testing

// ADR-0185: a matrix runs each machine's clone as a run job, as many at once as the Mac's limits allow; a machine that
// fails stops none of the others, and every clone is gone however the matrix ends.
@Suite(.timeLimit(.minutes(1))) struct TestMatrixTests {
    let store = FakeMachineStore()
    let supervisor: VirtualMachineSupervisor
    let editions = FakeEditionSource(.pro())

    init() {
        supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(), library: .fake(store: store),
            hostNetwork: FakeHostNetwork(), processes: FakeProcessMonitor(), processIdentifier: 1, version: "1",
            timing: VirtualMachineSupervisor.Timing(rejoinGrace: .milliseconds(10)))
    }

    @discardableResult
    func machine(_ name: String, _ system: GuestOperatingSystem = .linux, gib: UInt64 = 2) async throws
        -> MachineConfiguration
    {
        let machine = MachineConfiguration(
            name: name, operatingSystem: system, cpuCount: 2, memorySize: gib << 30, diskSize: 64 << 30,
            network: .nat(macAddress: MACAddress.randomLocallyAdministered()),
            display: DisplaySpec(width: 1280, height: 800), account: GuestAccount(user: "ana"))
        try await store.update(machine)
        return machine
    }

    func matrix(_ jobs: FakeRunJobs) -> TestMatrix {
        TestMatrix(
            machines: supervisor, jobs: jobs, editions: editions,
            timing: TestMatrix.Timing(poll: .milliseconds(10), cancelWait: .seconds(5)))
    }

    func request(_ machines: [String], parallel: Int? = nil) -> MatrixRequest {
        MatrixRequest(
            machines: machines, process: GuestProcessRequest(["make", "test"]), copiesOut: ["/tmp/out.xml"],
            folder: "/Users/ana/matrix", parallel: parallel)
    }

    func eventually(_ condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !(try await condition()), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await condition())
    }

    // MARK: - Results

    @Test func aMachineThatFailsStopsNoneOfTheOthers() async throws {
        for name in ["ubuntu", "fedora", "debian", "arch"] {
            try await machine(name)
        }
        let jobs = FakeRunJobs(scripts: [
            "ubuntu": .exits(0, stdout: "12 passed\n"),
            "fedora": .exits(1, stdout: "1 failed\n", stderr: "assertion\n"),
            "debian": .fails(.controlFailed("debian-run did not start."), at: .start),
        ])
        await jobs.refuseStarts(of: "arch", with: .storageFailed("No room for a clone."))
        let matrix = matrix(jobs)

        let run = await matrix.run(try await matrix.plan(request(["ubuntu", "fedora", "debian", "arch"])))

        let outcomes = run.result.machines.map { ($0.machine, $0.outcome) }
        #expect(outcomes.map(\.0) == ["ubuntu", "fedora", "debian", "arch"])
        #expect(outcomes.map(\.1) == [.passed, .failed, .error, .error])
        #expect(run.result.outcome == .error)
        #expect(Set(await jobs.started) == ["ubuntu", "fedora", "debian"])
        #expect(await jobs.clones.isEmpty, "every clone that was made is gone")
        let fedora = run.result.machines[1]
        #expect(fedora.exit?.exitCode == 1)
        #expect(fedora.steps.first { $0.step == .program }?.outcome == .failed)
        #expect(String(decoding: run.kept["fedora"]?[.standardError]?.data ?? Data(), as: UTF8.self) == "assertion\n")
        let debian = run.result.machines[2]
        #expect(debian.failure?.explanation.problem.description.contains("did not start") == true)
        #expect(debian.steps.map(\.outcome) == [.passed, .error, .skipped, .skipped, .passed])
        #expect(run.result.machines[3].steps.first?.outcome == .error)
        #expect(run.result.machines[3].job == nil)
    }

    @Test func passesWhenEveryProgramExitedZero() async throws {
        try await machine("ubuntu")
        try await machine("fedora")
        let jobs = FakeRunJobs()
        let matrix = matrix(jobs)
        let events = Mutex<[String]>([])

        let run = await matrix.run(try await matrix.plan(request(["ubuntu", "fedora"]))) { event in
            if case .ended(let result) = event {
                events.withLock { $0.append(result.machine) }
            }
        }

        #expect(run.result.outcome == .passed)
        #expect(Set(events.withLock { $0 }) == ["ubuntu", "fedora"])
        #expect(run.result.report == "/Users/ana/matrix/junit.xml")
        let requests = await jobs.requests(of: "ubuntu")
        #expect(requests.first?.queue == true, "a clone waits in osmatesd's line for a place other machines hold")
        #expect(
            requests.first?.copiesOut == [
                FileCopy(host: "/Users/ana/matrix/ubuntu/artifacts/out.xml", guest: "/tmp/out.xml")
            ])
    }

    // Each stream goes to its machine's file as it is read, and the report keeps its end.
    @Test func writesEachStream() async throws {
        try await machine("ubuntu")
        let jobs = FakeRunJobs(scripts: ["ubuntu": .exits(0, stdout: "out\n", stderr: "err\n")])
        let matrix = matrix(jobs)
        let written = Mutex<[String: Data]>([:])

        let run = await matrix.run(try await matrix.plan(request(["ubuntu"]))) { _ in
        } output: { machine, stream, data in
            written.withLock { $0["\(machine)/\(stream.rawValue)", default: Data()].append(data) }
        }

        #expect(written.withLock { $0 } == ["ubuntu/stdout": Data("out\n".utf8), "ubuntu/stderr": Data("err\n".utf8)])
        #expect(
            run.result.machines[0].output == [
                MatrixStreamOutput(stream: .standardOutput, bytes: 4, file: "/Users/ana/matrix/ubuntu/stdout.txt"),
                MatrixStreamOutput(stream: .standardError, bytes: 4, file: "/Users/ana/matrix/ubuntu/stderr.txt"),
            ])
    }

    @Test func aStreamThatCannotBeWrittenHasNoFile() async throws {
        try await machine("ubuntu")
        let jobs = FakeRunJobs(scripts: ["ubuntu": .exits(0, stdout: "out\n")])
        let matrix = matrix(jobs)

        let run = await matrix.run(try await matrix.plan(request(["ubuntu"]))) { _ in
        } output: { _, _, _ in
            throw CocoaError(.fileWriteNoPermission)
        }

        #expect(run.result.machines[0].output.first?.file == nil)
        #expect(run.result.machines[0].output.first?.bytes == 4)
        #expect(run.result.outcome == .passed)
    }

    @Test func aCloneThatStayedFailsItsMachine() async throws {
        try await machine("ubuntu")
        let jobs = FakeRunJobs(scripts: ["ubuntu": .keepsClone])
        let matrix = matrix(jobs)

        let run = await matrix.run(try await matrix.plan(request(["ubuntu"])))

        #expect(run.result.machines[0].outcome == .failed)
        #expect(run.result.machines[0].steps.last?.step == .delete)
        #expect(run.result.machines[0].steps.last?.outcome == .failed)
    }

    // MARK: - Limits

    @Test func runsAtMostTwoMacOSMachinesAtOnce() async throws {
        for name in ["mac-1", "mac-2", "mac-3", "ubuntu"] {
            try await machine(name, name == "ubuntu" ? .linux : .macOS, gib: 4)
        }
        let jobs = FakeRunJobs(
            scripts: ["mac-1": .holds, "mac-2": .holds, "mac-3": .holds, "ubuntu": .holds],
            systems: ["mac-1": .macOS, "mac-2": .macOS, "mac-3": .macOS])
        let matrix = matrix(jobs)
        let plan = try await matrix.plan(request(["mac-1", "mac-2", "mac-3", "ubuntu"]))
        let running = Task { await matrix.run(plan) }

        try await eventually { await jobs.running.count == 3 }
        try await Task.sleep(for: .milliseconds(100))
        #expect(
            Set(await jobs.running) == ["mac-1", "mac-2", "ubuntu"], "the third macOS machine holds back no Linux one")
        await jobs.release("mac-1", with: .exits(0))
        try await eventually { await jobs.running.contains("mac-3") }
        for name in ["mac-2", "mac-3", "ubuntu"] {
            await jobs.release(name, with: .exits(0))
        }

        let run = await running.value
        #expect(run.result.outcome == .passed)
        #expect(await jobs.peakMacOS == 2)
    }

    // 32 GiB less the 4 the Mac keeps and the 8 that run already leave 20: two 8 GiB clones, not three.
    @Test func keepsTheMemoryTheMacNeeds() async throws {
        let other = try await machine("server", gib: 8)
        _ = try await supervisor.startMachine(named: "server")
        _ = other
        for name in ["a", "b", "c"] {
            try await machine(name, gib: 8)
        }
        let jobs = FakeRunJobs(
            scripts: ["a": .holds, "b": .holds, "c": .holds], memory: ["a": 8 << 30, "b": 8 << 30, "c": 8 << 30])
        let matrix = matrix(jobs)
        let plan = try await matrix.plan(request(["a", "b", "c"]))
        #expect(plan.limits.memory == 20 << 30)
        let running = Task { await matrix.run(plan) }

        try await eventually { await jobs.running.count == 2 }
        try await Task.sleep(for: .milliseconds(100))
        #expect(await jobs.running.count == 2)
        await jobs.release("a", with: .exits(0))
        try await eventually { await jobs.running.contains("c") }
        await jobs.release("b", with: .exits(0))
        await jobs.release("c", with: .exits(0))

        #expect(await running.value.result.outcome == .passed)
        #expect(await jobs.peakMemory == 16 << 30)
    }

    @Test func takesAtMostTheCapAsked() async throws {
        for name in ["a", "b", "c"] {
            try await machine(name)
        }
        let jobs = FakeRunJobs(scripts: ["a": .holds, "b": .holds, "c": .holds])
        let matrix = matrix(jobs)
        let running = Task { await matrix.run(try await matrix.plan(request(["a", "b", "c"], parallel: 1))) }

        try await eventually { await jobs.running == ["a"] }
        await jobs.release("a", with: .exits(0))
        try await eventually { await jobs.running == ["b"] }
        await jobs.release("b", with: .exits(0))
        try await eventually { await jobs.running == ["c"] }
        await jobs.release("c", with: .exits(0))

        _ = try await running.value
        #expect(await jobs.peak == 1)
    }

    // MARK: - Cancel

    // Control-C cancels every run, each of which deletes its clone, and the machines not started never start.
    @Test func aCancelCancelsEveryRunAndItsClone() async throws {
        for name in ["a", "b", "c"] {
            try await machine(name)
        }
        let jobs = FakeRunJobs(scripts: ["a": .holds, "b": .holds, "c": .holds])
        let matrix = matrix(jobs)
        let plan = try await matrix.plan(request(["a", "b", "c"], parallel: 2))
        let running = Task { await matrix.run(plan) }
        try await eventually { await jobs.running.count == 2 }

        running.cancel()
        let run = await running.value

        #expect(Set(await jobs.cancelled) == ["a", "b"])
        #expect(await jobs.clones.isEmpty)
        #expect(await jobs.running.isEmpty)
        #expect(Set(await jobs.started) == ["a", "b"], "c never started")
        #expect(run.result.outcome == .cancelled)
        #expect(run.result.machines.map(\.outcome) == [.cancelled, .cancelled, .cancelled])
        #expect(run.result.machines[0].steps.last == MatrixStepResult(step: .delete, outcome: .passed))
        #expect(run.result.machines[2].steps.allSatisfy { $0.outcome == .skipped })
    }

    // MARK: - Refusals

    @Test func refusesWithoutPro() async throws {
        try await machine("ubuntu")
        editions.set(.free(.account))
        let jobs = FakeRunJobs()

        await #expect(throws: ServiceError.editionRequired(.testMatrix, .free(.account))) {
            try await matrix(jobs).plan(request(["ubuntu"]))
        }
        #expect(await jobs.started.isEmpty)
    }

    @Test func refusesAMachineWithoutAScriptForItsSystem() async throws {
        try await machine("win11", .windows, gib: 4)
        var asked = request(["win11"])
        asked.scripts = [MatrixScript(path: "/Users/ana/test.sh")]

        await #expect(throws: ServiceError.self) { try await matrix(FakeRunJobs()).plan(asked) }
    }

    @Test func refusesAnUnknownOrRepeatedMachine() async throws {
        let ubuntu = try await machine("ubuntu")
        let matrix = matrix(FakeRunJobs())

        await #expect(throws: ServiceError.noSuchMachine("nope")) { try await matrix.plan(request(["nope"])) }
        await #expect(throws: ServiceError.self) {
            try await matrix.plan(request(["ubuntu", ubuntu.id.description]))
        }
    }
}
