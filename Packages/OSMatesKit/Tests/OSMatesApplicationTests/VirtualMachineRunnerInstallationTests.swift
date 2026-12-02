import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// ADR-0063: an installation's worker ends with its creation.
extension VirtualMachineRunnerTests {
    static let installation = MachineAssignment.Installation()
    static let installationLock = URL(filePath: "/fake/Machines/.install.creating/worker.lock")
    static let refusal = ServiceError.installationEnded("win's creation ended")

    func installingRunner(
        _ coordinator: FakeWorkerCoordinator, bundleLock: FakeBundleLock = FakeBundleLock(),
        retryDelays: [Duration] = [.milliseconds(1)], installRejoinLimit: Duration = .seconds(60)
    ) -> VirtualMachineRunner {
        VirtualMachineRunner(
            id: spec.id, worker: 77, coordinator: coordinator, engine: engine, hostNetwork: FakeHostNetwork(),
            bundleLock: bundleLock,
            retryDelays: retryDelays,
            timing: VirtualMachineRunner.Timing(
                heartbeatInterval: .milliseconds(20), heartbeatTimeout: .milliseconds(200),
                installRejoinLimit: installRejoinLimit),
            guestAgents: .success(FakeGuestAgent.packages))
    }

    func runningInstallation(
        retryDelays: [Duration] = [.milliseconds(1)], installRejoinLimit: Duration = .seconds(60)
    ) async throws -> (VirtualMachineRunner, FakeMachine, Task<Void, Never>, FakeWorkerCoordinator) {
        let assignment = MachineAssignment(spec: spec, lock: Self.installationLock, installation: Self.installation)
        let coordinator = FakeWorkerCoordinator(assignment: assignment)
        let runner = installingRunner(
            coordinator, retryDelays: retryDelays, installRejoinLimit: installRejoinLimit)
        let run = Task { await runner.run(assignment) }
        try await eventually { coordinator.reportedStates == [.running] }
        let machine = try #require(engine.machines.first)
        return (runner, machine, run, coordinator)
    }

    var macOSInstall: VirtualMachineSpec {
        var spec = spec
        spec.boot = .macOS(
            MacOSBoot(
                hardwareModel: URL(filePath: "/m/hardware-model.bin"),
                auxiliaryStorage: URL(filePath: "/m/auxiliary-storage.bin"),
                restoreImage: URL(filePath: "/m/restore.ipsw")))
        return spec
    }

    // An installer that has reported half of its progress and goes on until released.
    func installingMacOS() async throws -> (VirtualMachineRunner, Task<Void, Never>, FakeWorkerCoordinator) {
        let assignment = MachineAssignment(
            spec: macOSInstall, lock: Self.installationLock, installation: Self.installation)
        let coordinator = FakeWorkerCoordinator(assignment: assignment)
        engine.holdInstallations()
        let runner = installingRunner(coordinator)
        let run = Task { await runner.run(assignment) }
        try await eventually { coordinator.progress == [0.5] }
        return (runner, run, coordinator)
    }

    @Test func anInstallationHoldsItsBundleLockBeforeItBuildsTheMachine() async throws {
        let lock = FakeBundleLock()
        let assignment = MachineAssignment(spec: spec, lock: Self.installationLock, installation: Self.installation)
        let coordinator = FakeWorkerCoordinator(assignment: assignment)
        engine.holdMachines()

        let run = Task { await installingRunner(coordinator, bundleLock: lock).run(assignment) }

        try await eventually { !lock.acquisitions.isEmpty }
        #expect(lock.acquisitions.map(\.file) == [Self.installationLock])
        #expect(lock.acquisitions.map(\.holder.pid) == [77])
        #expect(engine.machines.isEmpty)
        engine.releaseMachines()
        try await eventually { coordinator.reportedStates == [.running] }
        engine.machines.first?.finish(with: .stopped)
        await run.value
    }

    // Before the machine is built, and before the macOS installer starts.
    @Test(arguments: [false, true])
    func anInstallationWhoseStagedFilesAnotherWorkerHoldsFails(installsMacOS: Bool) async throws {
        let lock = FakeBundleLock()
        lock.setHolder(21, at: Self.installationLock)
        let assignment = MachineAssignment(
            spec: installsMacOS ? macOSInstall : spec, lock: Self.installationLock, installation: Self.installation)
        let coordinator = FakeWorkerCoordinator(assignment: assignment)

        await installingRunner(coordinator, bundleLock: lock).run(assignment)

        #expect(
            coordinator.reports == [
                .init(state: .failed, detail: "Another worker (process 21) holds \(spec.name)'s staged files.")
            ])
        #expect(engine.machines.isEmpty && engine.installations.isEmpty)
    }

    @Test func anInstallationRunsWithoutItsLockOnAVolumeWithoutLocks() async throws {
        let lock = FakeBundleLock()
        lock.isUnsupported = true
        let assignment = MachineAssignment(spec: spec, lock: Self.installationLock, installation: Self.installation)
        let coordinator = FakeWorkerCoordinator(assignment: assignment)

        let run = Task { await installingRunner(coordinator, bundleLock: lock).run(assignment) }

        try await eventually { coordinator.reportedStates == [.running] }
        engine.machines.first?.finish(with: .stopped)
        await run.value
    }

    // Its reports would reach the record of another worker that installs the machine.
    @Test func anInstallationEndsWhenItsRejoinIsRefused() async throws {
        let (runner, machine, run, coordinator) = try await runningInstallation()
        let window = LatestReport(await runner.reports())
        coordinator.refuseRejoins(with: Self.refusal)
        let reported = coordinator.reports

        await runner.rejoin()
        await run.value

        #expect(machine.stopRequests == 0 && machine.guest.powerOffs == 0, "the guest is not asked")
        try await eventually { window.report?.state == .stopped }
        #expect(window.report?.detail == Self.refusal.description)
        #expect(coordinator.reports == reported)
        #expect(coordinator.rejoins.map(\.installation) == [Self.installation])
    }

    // The second attempt would come long after the limit, which a loaded host does not reach either.
    @Test func anInstallationEndsWithoutADaemonAtTheLimit() async throws {
        let retry = Duration.seconds(45)
        let (runner, machine, run, coordinator) = try await runningInstallation(
            retryDelays: [retry], installRejoinLimit: .seconds(5))
        let window = LatestReport(await runner.reports())
        coordinator.failRejoins()
        let reported = coordinator.reports
        let started = ContinuousClock.now

        let rejoin = Task { await runner.rejoin() }

        try await eventually { coordinator.rejoins.count == 1 }
        #expect(await machine.isRunning, "a failed attempt leaves the installation running until the limit")
        await rejoin.value
        await run.value
        #expect(ContinuousClock.now - started >= .seconds(5), "at the limit")
        #expect(ContinuousClock.now - started < retry, "before the second attempt")
        #expect(coordinator.rejoins.count == 1)
        try await eventually { window.report?.state == .stopped }
        #expect(window.report?.detail == "No osmatesd took the installation back within 5 seconds.")
        #expect(coordinator.reports == reported)
    }

    // Past an installation's limit: attempts go on twice the limit after the first.
    @Test func aMachineKeepsRetryingItsRejoin() async throws {
        let limit = Duration.milliseconds(100)
        let assignment = MachineAssignment(spec: spec)
        let coordinator = FakeWorkerCoordinator(assignment: assignment)
        let runner = installingRunner(coordinator, installRejoinLimit: limit)
        let run = Task { await runner.run(assignment) }
        try await eventually { coordinator.reportedStates == [.running] }
        let machine = try #require(engine.machines.first)
        coordinator.failRejoins()

        let rejoin = Task { await runner.rejoin() }

        try await eventually { !coordinator.rejoins.isEmpty }
        try await Task.sleep(for: limit * 2, clock: .suspending)
        let pastTheLimit = coordinator.rejoins.count
        try await eventually { coordinator.rejoins.count > max(pastTheLimit, 10) }
        #expect(await machine.isRunning)
        coordinator.acceptRejoins()
        await rejoin.value
        #expect(coordinator.answeredRejoins.count == 1)
        machine.finish(with: .stopped)
        await run.value
    }

    // Also when a daemon's answer leaves the installation out.
    @Test func anInstallationKeepsItsAssignmentAcrossRejoins() async throws {
        let (runner, _, run, coordinator) = try await runningInstallation()
        let window = LatestReport(await runner.reports())
        coordinator.answerRejoins(with: MachineAssignment(spec: spec))

        await runner.rejoin()
        await runner.rejoin()
        coordinator.refuseRejoins(with: Self.refusal)
        await runner.rejoin()
        await run.value

        #expect(coordinator.answeredRejoins.map(\.installation) == [nil, nil])
        #expect(coordinator.rejoins.map(\.installation) == Array(repeating: Self.installation, count: 3))
        try await eventually { window.report?.state == .stopped }
        #expect(window.report?.detail == Self.refusal.description)
    }

    // From its check-in on, before its machine is built.
    @Test func anInstallationThatLosesItsDaemonBeforeItsMachineRunsEndsAtTheLimit() async throws {
        let coordinator = FakeWorkerCoordinator(
            assignment: MachineAssignment(spec: spec, lock: Self.installationLock, installation: Self.installation))
        let runner = installingRunner(coordinator, installRejoinLimit: .milliseconds(100))
        let window = LatestReport(await runner.reports())
        let assignment = try await runner.checkIn()
        coordinator.failRejoins()

        await runner.rejoin()
        coordinator.acceptRejoins()
        await runner.rejoin()
        #expect(coordinator.answeredRejoins.isEmpty, "a daemon that comes back after the limit")
        let run = Task { await runner.run(assignment) }
        try await eventually { window.report?.state.isFinal == true }

        #expect(!coordinator.rejoins.isEmpty)
        #expect(coordinator.rejoins.allSatisfy { $0.state == .starting && $0.installation == Self.installation })
        #expect(window.report?.state == .stopped)
        #expect(window.report?.detail == "No osmatesd took the installation back within 100 milliseconds.")
        #expect(coordinator.reports.isEmpty)
        let machine = try #require(engine.machines.first)
        #expect(await !machine.isRunning, "it never started")
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func aMacOSInstallationRejoinsWhileItInstalls() async throws {
        let (runner, run, coordinator) = try await installingMacOS()

        await runner.rejoin()

        #expect(coordinator.rejoins.map(\.state) == [.starting])
        #expect(coordinator.rejoins.map(\.installation) == [Self.installation])
        engine.releaseInstallations()
        await run.value
        #expect(coordinator.reports.last == .init(state: .stopped, detail: "macOS is installed."))
    }

    @Test func aMacOSInstallationEndsWhenItsRejoinIsRefused() async throws {
        let (runner, run, coordinator) = try await installingMacOS()
        let window = LatestReport(await runner.reports())
        coordinator.refuseRejoins(with: Self.refusal)

        await runner.rejoin()
        await run.value

        try await eventually { window.report?.state == .failed }
        #expect(window.report?.detail == Self.refusal.description)
        #expect(coordinator.reports.isEmpty && coordinator.progress == [0.5])
        engine.releaseInstallations()
    }

    // Its creation's end gives the worker 10 seconds, too few for a late read of the stop code.
    @Test(.timeLimit(.minutes(1))) func anInstallationsRestartLoopDoesNotWaitForALateRead() async throws {
        let recognizer = FakeTextRecognizer(answers: [.held(Self.stopCode)])
        let (_, machine, run, coordinator) = try await windowsMachine(
            recognizer: recognizer,
            timing: Self.windowsTiming(restartReadWait: .milliseconds(100), screenReadWait: .seconds(45)),
            installation: Self.installation
        ) { $0.isReachable = false }
        let ended = Locked(false)
        let watch = Task {
            await run.value
            ended.withLock { $0 = true }
        }

        try await restart(machine, times: 5)
        try await eventually { ended.value }
        recognizer.releaseHeldReads()
        await watch.value

        #expect(machine.stops == 1)
        #expect(
            coordinator.reports.last
                == .init(
                    state: .failed,
                    detail: "Windows restarted 5 times in a row, each within 3 minutes of starting, so OSMates turned "
                        + "it off. Its screen was not read in time."))
    }

    @Test func powerOffEndsAMacOSInstallation() async throws {
        let (runner, run, coordinator) = try await installingMacOS()

        await runner.powerOff()
        await run.value

        #expect(coordinator.reports.last == .init(state: .failed, detail: VirtualMachineRunner.poweredOff))
        engine.releaseInstallations()
    }

    @Test func aPowerOffWhileTheMachineStartsStopsItOnceStarted() async throws {
        let (runner, machine, run, coordinator) = try await startingMachine()

        await runner.powerOff()
        machine.releaseStart()
        try await eventually { coordinator.reportedStates.last == .stopped }

        #expect(await !machine.isRunning)
        #expect(
            coordinator.reports == [
                .init(state: .stopping), .init(state: .stopped, detail: VirtualMachineRunner.poweredOff),
            ])
        machine.finish(with: .stopped)
        await run.value
    }

    // Virtualization.framework's machine runs while it starts, and refuses a stop until it is done.
    @Test func aPowerOffThatAStartingMachineRefusesStopsItOnceStarted() async throws {
        let (runner, machine, run, coordinator) = try await startingMachine()
        machine.runWhileHeld()
        machine.failStopsWhileStarting()
        try await eventually { await machine.isRunning }

        await runner.powerOff()
        machine.releaseStart()
        try await eventually { coordinator.reportedStates.last == .stopped }

        #expect(await !machine.isRunning)
        #expect(
            coordinator.reports == [
                .init(state: .stopping), .init(state: .stopping),
                .init(state: .stopped, detail: VirtualMachineRunner.poweredOff),
            ])
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func aPowerOffBeforeTheMachineStartsStopsTheRun() async throws {
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        let runner = makeRunner(coordinator)
        engine.holdMachines()
        let run = Task { await runner.run(MachineAssignment(spec: spec)) }
        try await Task.sleep(for: .milliseconds(50))

        await runner.powerOff()
        engine.releaseMachines()
        await run.value

        let machine = try #require(engine.machines.first)
        #expect(await !machine.isRunning)
        #expect(coordinator.reports == [.init(state: .stopped, detail: VirtualMachineRunner.poweredOff)])
    }

    // ADR-0091: the quit's Shut Down ends an installation, as its question says, and a machine not made yet never
    // starts.
    @Test func aQuitsShutDownEndsAMacOSInstallation() async throws {
        let (runner, run, coordinator) = try await installingMacOS()

        try await runner.quit(.shutDown)

        #expect(
            coordinator.reports.last == .init(state: .failed, detail: VirtualMachineRunner.shutDownBeforeStart))
        #expect(await runner.stopEndsWorker)
        await run.value
        engine.releaseInstallations()
    }

    @Test func aQuitsShutDownBeforeTheMachineIsMadeKeepsItFromStarting() async throws {
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        let runner = makeRunner(coordinator)
        engine.holdMachines()
        let run = Task { await runner.run(MachineAssignment(spec: spec)) }
        try await eventually { engine.machinesBeingMade == 1 }

        let quit = Task { try await runner.quit(.shutDown) }
        try await eventually { await runner.stopEndsWorker }
        engine.releaseMachines()
        try await quit.value
        await run.value

        let machine = try #require(engine.machines.first)
        #expect(await !machine.isRunning)
        #expect(coordinator.reports == [.init(state: .stopped, detail: VirtualMachineRunner.shutDownBeforeStart)])
    }
}
