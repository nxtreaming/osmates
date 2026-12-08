import Darwin
import Foundation
import OSMatesDomain
import OSMatesIntegrationSupport
import OSMatesTesting
import Testing

// Each test cuts osmatesd, so it refuses to start while another creation is in progress (ADR-0063).
extension IntegrationTests.Library {
    static let installsWindows: ConditionTrait = .enabled(
        if: WindowsRun.Settings.current.iso != nil, "Set OSMATES_WINDOWS_ISO to the ISO image of Windows 11 for Arm.")

    struct Installation {
        let name: String
        let id: VirtualMachineID
        let worker: Int32
        let creating: Process
    }

    // A creation whose Setup runs in its worker, as `vm info` and the worker's process show.
    func installation(in environment: IntegrationEnvironment) async throws -> Installation {
        let iso = try #require(WindowsRun.Settings.current.iso)
        let busy = try listing(environment).creations.filter {
            if case .inProgress = $0.state { true } else { false }
        }
        try #require(busy.isEmpty, "\(busy.map(\.name)) is being created; these tests cut osmatesd")
        let name = "it-cw-\(UUID().uuidString.prefix(6).lowercased())"
        let creating = try environment.startCreating(
            [
                name, "--image", "windows", "--iso", iso.path, "--user", WindowsBaseManifest.account,
                "--password-stdin",
            ], input: IntegrationTests.Windows.password + "\n")
        var found: (id: VirtualMachineID, worker: Int32)?
        let installing = try await environment.eventually(timeout: .seconds(600)) {
            guard let status = try creation(name, in: environment),
                case .inProgress(.installingWindows, _) = status.state,
                let worker = environment.workers(of: status.id).first,
                try environment.info(of: name).status.state == .running
            else { return false }
            found = (status.id, worker)
            return true
        }
        guard installing, let found else {
            creating.terminate()
            environment.delete(name)
            throw CommandFailure(command: "vm create \(name)", output: "Setup did not run in 10 minutes")
        }
        return Installation(name: name, id: found.id, worker: found.worker, creating: creating)
    }

    func isGone(_ installation: Installation, in environment: IntegrationEnvironment) throws -> Bool {
        let staging = IntegrationTests.CloudImages.library.appending(
            path: ".\(installation.id).creating", directoryHint: .isDirectory)
        let listed = try listing(environment)
        return environment.workers(of: installation.id).isEmpty
            && !FileManager.default.fileExists(atPath: staging.path)
            && !listed.machines.contains { $0.status.name == installation.name }
            && !listed.creations.contains { $0.name == installation.name }
    }

    // A cut of osmatesd leaves every machine that ran running, with its worker, and osmatesd lists it (ADR-0010).
    func expectStillRunning(_ before: [(name: String, worker: Int32)], in environment: IntegrationEnvironment) {
        let after = (try? environment.runningMachines()) ?? []
        for machine in before where !after.contains(where: { $0 == machine }) {
            Issue.record("\(machine.name) ran in worker \(machine.worker) before osmatesd was cut, and not after")
        }
    }

    static func seconds(since start: ContinuousClock.Instant) -> String {
        String(format: "%.1f", (ContinuousClock.now - start) / .seconds(1))
    }

    @Test(installsWindows, .timeLimit(.minutes(20)))
    func anInstallWorkerRejoinsARestartedDaemonAndEndsBeforeTheDeleteReturns() async throws {
        let environment = try #require(environment)
        let before = try environment.runningMachines()
        let installation = try await installation(in: environment)
        defer { installation.creating.terminate() }
        defer { environment.remove(installation.name) }

        try environment.killDaemon()

        #expect(
            try await environment.eventually(timeout: .seconds(30)) {
                guard case .inProgress(.installingWindows, _)? = try creation(installation.name, in: environment)?.state
                else { return false }
                return try environment.info(of: installation.name).status.workerProcessIdentifier
                    == installation.worker
            }, "the restarted osmatesd did not take the installation back")
        let asked = ContinuousClock.now
        try environment.run(environment.cli, "vm", "delete", installation.name)
        let took = ContinuousClock.now - asked
        #expect(took < .seconds(25), "vm delete took \(took)")
        #expect(try isGone(installation, in: environment))
        print("vm delete of an installation returned in \(Self.seconds(since: asked)) s, its worker gone.")
        expectStillRunning(before, in: environment)
    }

    @Test(installsWindows, .timeLimit(.minutes(20)))
    func cancellingAnInstallEndsItsWorker() async throws {
        let environment = try #require(environment)
        let installation = try await installation(in: environment)
        defer { installation.creating.terminate() }
        defer { environment.remove(installation.name) }

        let asked = ContinuousClock.now
        kill(installation.creating.processIdentifier, SIGINT)

        let ended = try await environment.eventually(timeout: .seconds(25)) { !installation.creating.isRunning }
        #expect(ended, "vm create did not end 25 seconds after Control-C")
        // A cancelled job ends `vm create` with CleanExit, status 0; terminationStatus raises while it still runs.
        if ended {
            #expect(installation.creating.terminationReason == .exit && installation.creating.terminationStatus == 0)
        }
        #expect(try isGone(installation, in: environment))
        print("Control-C ended the creation in \(Self.seconds(since: asked)) s, its worker gone.")
    }

    // Only Setup's own shutdown makes a machine of the creation; a stopped one stays for Resume or Delete (ADR-0072).
    @Test(installsWindows, .timeLimit(.minutes(20)))
    func stoppingAnInstallFailsItsCreation() async throws {
        let environment = try #require(environment)
        let installation = try await installation(in: environment)
        defer { installation.creating.terminate() }
        defer { environment.remove(installation.name) }
        let failure = "The installation failed: Windows was stopped before Setup finished."

        let asked = ContinuousClock.now
        try environment.run(environment.cli, "vm", "stop", installation.name)

        let ended = try await environment.eventually(timeout: .seconds(300)) { !installation.creating.isRunning }
        #expect(ended, "vm create did not end 300 seconds after vm stop")
        if ended {
            #expect(installation.creating.terminationStatus != 0)
            #expect(refusal(of: installation.creating).contains(failure), "\(refusal(of: installation.creating))")
        }
        if case .interrupted(.failed(let explanation))? = try creation(installation.name, in: environment)?.state {
            #expect(explanation.description == failure)
        } else {
            Issue.record("expected the creation interrupted by its failure")
        }
        #expect(environment.workers(of: installation.id).isEmpty)
        #expect(try !listing(environment).machines.contains { $0.status.name == installation.name })
        print("vm stop ended the creation in \(Self.seconds(since: asked)) s, its worker gone.")
        try environment.run(environment.cli, "vm", "delete", installation.name)
        #expect(try isGone(installation, in: environment))
    }

    // With the LaunchAgent unregistered no osmatesd comes back, and the worker ends 60 seconds after it lost it.
    @Test(installsWindows, .timeLimit(.minutes(20)))
    func anInstallWorkerEndsWhenNoDaemonTakesItBack() async throws {
        let environment = try #require(environment)
        let before = try environment.runningMachines()
        let installation = try await installation(in: environment)
        defer { installation.creating.terminate() }
        defer { environment.remove(installation.name) }

        let cut = ContinuousClock.now
        try environment.unregisterDaemon()
        defer {
            _ = try? environment.registerDaemon()
            _ = try? environment.ensureDaemonRunsFromApp()
        }

        try await Task.sleep(for: .seconds(45))
        #expect(kill(installation.worker, 0) == 0, "the worker ended before 45 seconds")
        let ended = try await environment.eventually(timeout: .seconds(45)) { kill(installation.worker, 0) != 0 }
        #expect(ended, "the worker still ran 90 seconds after osmatesd went")
        print("The worker ended \(Self.seconds(since: cut)) s after osmatesd was unregistered.")
        try environment.registerDaemon()
        try environment.ensureDaemonRunsFromApp()
        #expect(
            try await environment.eventually(timeout: .seconds(90)) {
                try creation(installation.name, in: environment)?.state == .interrupted(.installerStopped)
            })
        try environment.run(environment.cli, "vm", "delete", installation.name)
        #expect(try isGone(installation, in: environment))
        expectStillRunning(before, in: environment)
    }

    // A worker that cannot rejoin still holds the creation's files, which the restarted osmatesd finds by their lock.
    @Test(installsWindows, .timeLimit(.minutes(20)))
    func aRestartedDaemonForceQuitsAnInstallWorkerThatDoesNotRejoin() async throws {
        let environment = try #require(environment)
        let before = try environment.runningMachines()
        let installation = try await installation(in: environment)
        defer { installation.creating.terminate() }
        defer { environment.remove(installation.name) }

        kill(installation.worker, SIGSTOP)
        try environment.killDaemon()
        let restarted = ContinuousClock.now
        _ = try listing(environment)

        let quit = try await environment.eventually(timeout: .seconds(90)) { kill(installation.worker, 0) != 0 }
        #expect(quit, "the stopped worker still ran 90 seconds after osmatesd restarted")
        print("The stopped worker was force-quit \(Self.seconds(since: restarted)) s after osmatesd restarted.")
        #expect(
            try await environment.eventually(timeout: .seconds(30)) {
                try creation(installation.name, in: environment)?.state == .interrupted(.installerStopped)
            })
        #expect(
            try environment.events(of: installation.name).contains {
                $0.contains("osmatesd force-quit a worker that still held \(installation.name)'s staged files.")
            })
        try environment.run(environment.cli, "vm", "delete", installation.name)
        #expect(try isGone(installation, in: environment))
        expectStillRunning(before, in: environment)
    }
}
