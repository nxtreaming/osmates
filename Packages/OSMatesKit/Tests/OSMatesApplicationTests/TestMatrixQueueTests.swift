import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Synchronization
import Testing

// ADR-0185: a run job logs its steps, and a matrix over osmatesd's own job queue leaves no clone behind.
@Suite(.timeLimit(.minutes(1))) struct TestMatrixQueueTests {
    let launcher = FakeWorkerLauncher()
    let store = FakeMachineStore()
    let host = FakeHostFileSystem()
    let supervisor: VirtualMachineSupervisor
    let jobs: JobQueue

    init() {
        supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: launcher, library: .fake(store: store),
            hostNetwork: FakeHostNetwork(), processes: FakeProcessMonitor(), processIdentifier: 1, version: "1",
            timing: VirtualMachineSupervisor.Timing(rejoinGrace: .milliseconds(10)))
        jobs = JobQueue(
            service: supervisor, output: FakeJobOutputStore(), host: host, startTimeout: .seconds(5))
    }

    func source(_ name: String) async throws -> MachineConfiguration {
        try await supervisor.createMachine(
            MachineRequest(name: name, image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
    }

    // Checks in each clone's worker with a guest whose programs exit as `exitCode` says for the clone's name, and
    // ends the worker once osmatesd stops the clone or turns it off, as a worker does.
    func workers(exitCode: @escaping @Sendable (String) -> Int32) -> Task<Void, Never> {
        let (launcher, store, supervisor) = (launcher, store, supervisor)
        return Task {
            var checked: [VirtualMachineID: (worker: Int32, control: FakeMachineControl)] = [:]
            var ended: Set<VirtualMachineID> = []
            var worker: Int32 = 100
            while !Task.isCancelled {
                for id in launcher.launched where checked[id] == nil {
                    guard let name = await store.configurations[id]?.name, name.contains("-run-") else { continue }
                    let code = exitCode(name)
                    let control = FakeMachineControl(
                        guest: FakeGuestAgent { command in
                            command.arguments.first == "make"
                                ? GuestCommandResult(exitCode: code, standardOutput: Data("\(name)\n".utf8))
                                : GuestCommandResult(exitCode: 0)
                        })
                    worker += 1
                    _ = try? await supervisor.checkIn(id, worker: worker, control: control)
                    try? await supervisor.report(.running, detail: nil, for: id)
                    checked[id] = (worker, control)
                }
                for (id, entry) in checked
                where entry.control.stopCount + entry.control.powerOffCount > 0 && !ended.contains(id) {
                    try? await supervisor.report(.stopped, detail: nil, for: id)
                    launcher.exit(entry.worker)
                    ended.insert(id)
                }
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
    }

    func clones() async -> [String] {
        await store.configurations.values.map(\.name).filter { $0.contains("-run-") }
    }

    func eventually(_ condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !(try await condition()), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await condition())
    }

    @Test func aRunLogsItsSteps() async throws {
        _ = try await source("base")
        host[file: "/Users/dat/in.txt"] = Data("in".utf8)
        let pilot = workers { _ in 0 }
        defer { pilot.cancel() }

        let job = try await jobs.startJob(
            .run(
                RunRequest(
                    source: "base", process: GuestProcessRequest(["make", "test"]),
                    copiesIn: [FileCopy(host: "/Users/dat/in.txt", guest: "/tmp/in.txt")])))
        let status = try await jobs.job(job.id, waiting: .seconds(20))

        #expect(status.state == .succeeded, "\(String(describing: status.failure))")
        let steps = try #require(status.steps)
        #expect(steps.map(\.step) == [.clone, .start, .copyIn, .program, .delete])
        #expect(steps.allSatisfy { $0.ended != nil && $0.problem == nil })
        #expect(zip(steps, steps.dropFirst()).allSatisfy { ($0.ended ?? .distantFuture) <= $1.started })
    }

    @Test func aFailedRunLogsTheStepItStoppedIn() async throws {
        _ = try await source("base")
        let pilot = workers { _ in 0 }
        defer { pilot.cancel() }

        let job = try await jobs.startJob(
            .run(
                RunRequest(
                    source: "base", process: GuestProcessRequest(["make", "test"]),
                    copiesIn: [FileCopy(host: "/Users/dat/missing.txt", guest: "/tmp/in.txt")])))
        let status = try await jobs.job(job.id, waiting: .seconds(20))

        #expect(status.state == .failed)
        #expect(status.steps?.map(\.step) == [.clone, .start, .copyIn, .delete])
    }

    // One machine's program fails; both run, both report, and both clones are gone.
    @Test func aMatrixLeavesNoCloneBehind() async throws {
        _ = try await source("ubuntu")
        _ = try await source("fedora")
        let pilot = workers { name in name.hasPrefix("fedora") ? 1 : 0 }
        defer { pilot.cancel() }
        let matrix = TestMatrix(
            machines: supervisor, jobs: jobs, editions: FakeEditionSource(.pro()),
            timing: TestMatrix.Timing(poll: .milliseconds(20)))
        let written = Mutex<[String: Data]>([:])

        let run = await matrix.run(
            try await matrix.plan(
                MatrixRequest(
                    machines: ["ubuntu", "fedora"], process: GuestProcessRequest(["make", "test"]),
                    folder: "/Users/dat/matrix"))
        ) { _ in
        } output: { machine, stream, data in
            written.withLock { $0["\(machine)/\(stream.rawValue)", default: Data()].append(data) }
        }

        #expect(run.result.machines.map(\.outcome) == [.passed, .failed])
        #expect(
            run.result.machines.map { $0.steps.map(\.step) } == [
                [.clone, .start, .program, .delete], [.clone, .start, .program, .delete],
            ])
        #expect(run.result.machines[1].exit?.exitCode == 1)
        let fedora = written.withLock { $0["fedora/stdout"] }.map { String(decoding: $0, as: UTF8.self) }
        #expect(fedora?.hasPrefix("fedora-run-") == true)
        try await eventually { await clones().isEmpty }
    }
}
