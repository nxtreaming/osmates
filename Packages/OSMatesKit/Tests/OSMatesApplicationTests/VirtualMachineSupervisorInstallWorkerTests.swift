import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Synchronization
import Testing

// A creation's worker ends with its creation, and a restarted daemon takes back only a live installation (ADR-0063).
extension VirtualMachineSupervisorTests {
    final class Seen: Sendable {
        private let value = Mutex<Bool?>(nil)

        var wasSeen: Bool? { value.withLock { $0 } }

        func see(_ seen: Bool) {
            value.withLock { $0 = seen }
        }
    }

    static let macRequest = macOSRequest

    // What a daemon that died during Setup leaves; its own launcher keeps worker 9 running for the next one.
    func installationLeftBehind() async throws -> (id: VirtualMachineID, assignment: MachineAssignment) {
        let gone = FakeWorkerLauncher()
        let first = makeSupervisor(workerExit: .milliseconds(10), launcher: gone)
        let creation = try createWindows(in: first)
        let id = try await launchedWorker(by: gone)
        let assignment = try await first.checkIn(id, worker: 9, control: control)
        try await first.report(.running, detail: nil, for: id)
        store.setConsole(Self.startsSetup, of: id)
        let record = try #require(await store.records[id])
        let staged = try #require(await store.staged[id])
        let media = store.stagingBundle(for: id).installationMedia
        creation.cancel()
        _ = try? await creation.value
        await store.record(record, received: [media: Data("ISO".utf8)])
        _ = try await store.stage(staged)
        return (id, assignment)
    }

    func installingWindows(
        _ supervisor: VirtualMachineSupervisor, job: JobID? = nil,
        progress: VirtualMachineSupervisor.CreationProgress? = nil
    ) async throws -> (Task<MachineConfiguration, any Error>, VirtualMachineID) {
        let media = HandedSource(try Self.windowsMedia())
        let creation = Task {
            try await supervisor.createMachine(Self.windowsRequest, media: media, job: job, progress: progress)
        }
        let id = try await launchedWorker()
        _ = try await supervisor.checkIn(id, worker: 9, control: control)
        try await supervisor.report(.running, detail: nil, for: id)
        store.setConsole(Self.startsSetup, of: id)
        try await Task.sleep(for: .milliseconds(300))
        return (creation, id)
    }

    // No cancel reaches the creation's own task, so the time limit lets the worker exit.
    func end<Value: Sendable>(of creation: Task<Value, any Error>, worker: Int32 = 9) async throws -> Value {
        try await withTaskCancellationHandler {
            try await creation.value
        } onCancel: { [launcher] in
            creation.cancel()
            launcher.exit(worker)
        }
    }

    func events(of id: VirtualMachineID, in supervisor: VirtualMachineSupervisor) async throws
        -> [VirtualMachineEvent.Kind]
    {
        try await supervisor.events(after: nil, of: id.description, waiting: .zero).map(\.kind)
    }

    func forceQuits(_ id: VirtualMachineID, in supervisor: VirtualMachineSupervisor) async throws -> [String] {
        try await events(of: id, in: supervisor).compactMap { kind in
            guard case .state(.stopped, let detail?) = kind, detail.contains("force-quit") else { return nil }
            return detail
        }
    }

    // MARK: - The end of a creation started here

    @Test func aFinishedInstallJoinsTheLibraryOnceItsWorkerExited() async throws {
        let supervisor = makeSupervisor()
        let (creation, id) = try await installingWindows(supervisor)

        try await supervisor.report(.stopped, detail: nil, for: id)

        try await eventually { try await state(of: "win", in: supervisor) == .inProgress(step: .finishing, job: nil) }
        try await Task.sleep(for: .milliseconds(200))
        #expect(await store.configurations[id] == nil, "the worker still runs")
        launcher.exit(9)
        let machine = try await creation.value
        #expect(await store.configurations[id] == machine)
        #expect(try await events(of: id, in: supervisor).last == .created)
        #expect(control.powerOffCount == 0, "Setup turned the machine off")
        #expect(launcher.forceTerminated.isEmpty)
    }

    @Test func forceQuitsAnInstallWorkerThatOutlivesItsStop() async throws {
        let supervisor = makeSupervisor(workerExit: .milliseconds(100))
        let (creation, id) = try await installingWindows(supervisor)

        try await supervisor.report(.stopped, detail: nil, for: id)

        let machine = try await creation.value
        #expect(launcher.forceTerminated == [9])
        #expect(await store.configurations[id] == machine)
        #expect(
            try await forceQuits(id, in: supervisor) == [
                "osmatesd force-quit the worker, which had not exited 100 milliseconds after its machine stopped."
            ])
        #expect(try await events(of: id, in: supervisor).last == .created)
    }

    // The worker exits at the power-off; a wait for any bound would outlast the suite's limit.
    @Test func cancellingAnInstallPowersItOffAndDiscardsOnceItsWorkerExited() async throws {
        let supervisor = makeSupervisor(
            workerExit: .seconds(3600), powerOffTimeout: .seconds(3600), forceQuitTimeout: .seconds(3600))
        let (creation, id) = try await installingWindows(supervisor)
        exitsOnPowerOff()
        let ranAtDiscard = Seen()
        await store.onDiscard { [launcher] _ in ranAtDiscard.see(launcher.isRunning(9)) }

        creation.cancel()

        await #expect(throws: CancellationError.self) { try await end(of: creation) }
        #expect(control.powerOffCount == 1)
        #expect(control.stopCount == 0 && launcher.forceTerminated.isEmpty)
        #expect(ranAtDiscard.wasSeen == false, "the staged files went after the worker")
        #expect(await store.records.isEmpty)
        #expect(await store.staged.isEmpty)
        #expect(secrets.keys.isEmpty)
        #expect(try await supervisor.creations().isEmpty)
        #expect(try await events(of: id, in: supervisor).last == .deleted)
    }

    // The worker exits at the power-off; a wait for any bound would outlast the suite's limit.
    @Test func cancellingAMacOSInstallAfterItsCheckInDiscardsItAtOnce() async throws {
        let supervisor = makeSupervisor(
            workerExit: .seconds(3600), powerOffTimeout: .seconds(3600), forceQuitTimeout: .seconds(3600),
            stopTimeout: .seconds(3600), turnOffWait: .seconds(3600))
        exitsOnPowerOff()
        let creation = Task { try await supervisor.createMachine(Self.macRequest) }
        let id = try await launchedWorker()
        _ = try await supervisor.checkIn(id, worker: 9, control: control)

        creation.cancel()

        await #expect(throws: CancellationError.self) { try await end(of: creation) }
        #expect(await store.records.isEmpty)
        #expect(await store.staged.isEmpty)
        #expect(await store.configurations.isEmpty)
        #expect(secrets.keys.isEmpty)
        #expect(try await supervisor.creations().isEmpty)
        #expect(try await events(of: id, in: supervisor).last == .deleted)
    }

    // The power-off and a wait for the worker's exit outlast the suite's limit: only the force-quit ends it.
    @Test func cancellingAnInstallForceQuitsAWorkerThatDoesNotAnswer() async throws {
        let supervisor = makeSupervisor(workerExit: .seconds(3600))
        let (creation, id) = try await installingWindows(supervisor)
        control.powerOffHangs = true

        creation.cancel()

        await #expect(throws: CancellationError.self) { try await creation.value }
        #expect(launcher.forceTerminated == [9])
        #expect(
            try await forceQuits(id, in: supervisor) == [
                "osmatesd force-quit the worker, which did not turn its machine off within 100 milliseconds."
            ])
        #expect(await store.staged.isEmpty)
    }

    // SIGKILL past the force-quit's bound, before the staged files go (ADR-0060).
    @Test func cancellingAnInstallKillsAWorkerThatOutlastsItsForceQuit() async throws {
        let supervisor = makeSupervisor(forceQuitTimeout: .milliseconds(300))
        let (creation, id) = try await installingWindows(supervisor)
        control.powerOffHangs = true
        launcher.outlastForceQuit(9)
        let ranAtDiscard = Seen()
        await store.onDiscard { [launcher] _ in ranAtDiscard.see(launcher.isRunning(9)) }
        let started = ContinuousClock.now

        creation.cancel()

        await #expect(throws: CancellationError.self) { try await creation.value }
        #expect(ContinuousClock.now - started >= .milliseconds(400))
        #expect(launcher.forceTerminated == [9] && launcher.killed == [9])
        #expect(ranAtDiscard.wasSeen == false, "the staged files went after the kill")
        #expect(
            try await forceQuits(id, in: supervisor) == [
                "osmatesd force-quit the worker, which did not turn its machine off within 100 milliseconds."
            ])
        #expect(await store.staged.isEmpty)
    }

    // The force-quit is the end's record, not the exit it caused, also when the library is listed meanwhile.
    @Test func aWorkerThatExitsWhileItIsForceQuitIsNotRecordedAsFailed() async throws {
        let supervisor = makeSupervisor(forceQuitTimeout: .seconds(5))
        let creation = try createWindows(in: supervisor)
        let id = try await launchedWorker()
        launcher.outlastForceQuit(9)

        creation.cancel()
        try await eventually(every: .milliseconds(5)) { launcher.forceTerminated == [9] }
        launcher.exit(9)
        _ = try await supervisor.library()

        await #expect(throws: CancellationError.self) { try await creation.value }
        #expect(launcher.killed.isEmpty)
        let states = try await events(of: id, in: supervisor).compactMap { kind -> VirtualMachineState? in
            if case .state(let state, _) = kind { state } else { nil }
        }
        #expect(states == [.starting, .stopped])
        #expect(
            try await forceQuits(id, in: supervisor) == ["osmatesd force-quit the worker, which had not checked in."])
    }

    @Test func forceQuitsAWorkerWhosePowerOffFailsAtOnce() async throws {
        let supervisor = makeSupervisor()
        let (creation, id) = try await installingWindows(supervisor)
        control.onPowerOff = { throw ServiceError.controlFailed("The machine is busy.") }
        let started = ContinuousClock.now

        creation.cancel()

        await #expect(throws: CancellationError.self) { try await creation.value }
        #expect(ContinuousClock.now - started < .seconds(2), "well before the exit wait's 10 seconds")
        #expect(launcher.forceTerminated == [9])
        #expect(
            try await forceQuits(id, in: supervisor) == [
                "osmatesd force-quit the worker, which could not turn its machine off: The worker could not carry out "
                    + "the request: The machine is busy."
            ])
    }

    // A worker whose session ends as it turns the machine off answers with an error, and exits by itself.
    @Test func aWorkerThatExitsBeforeThePowerOffAnswersIsNotForceQuit() async throws {
        let supervisor = makeSupervisor()
        let (creation, id) = try await installingWindows(supervisor)
        control.onPowerOff = { [launcher] in
            launcher.exit(9)
            throw ServiceError.controlFailed("The session with the worker ended.")
        }

        creation.cancel()

        await #expect(throws: CancellationError.self) { try await creation.value }
        #expect(launcher.forceTerminated.isEmpty)
        #expect(try await forceQuits(id, in: supervisor).isEmpty)
    }

    @Test func theCreationShowsStoppingWhileItsWorkerEnds() async throws {
        let supervisor = makeSupervisor()
        let job = JobID()
        let progress = Locked<[JobProgress]>([])
        let (creation, id) = try await installingWindows(supervisor, job: job) { update in
            progress.withLock { $0.append(update) }
        }

        creation.cancel()

        try await eventually { try await state(of: "win", in: supervisor) == .inProgress(step: .stopping, job: job) }
        #expect(progress.value.last?.message == "Stopping the installation")
        await #expect(throws: ServiceError.creationExists("win", interrupted: false)) {
            try await supervisor.resumeCreation(named: "win")
        }
        await #expect(throws: ServiceError.unknownMachine(id), "a check-in during the end") {
            try await supervisor.checkIn(id, worker: 9, control: control)
        }
        var spec = Fixtures.spec(name: "win")
        spec.id = id
        let assignment = MachineAssignment(
            spec: spec, lock: library.workerLock(of: id), installation: MachineAssignment.Installation())
        await #expect(throws: ServiceError.installationEnded("win's creation ended"), "its own worker's rejoin") {
            try await supervisor.rejoin(assignment, state: .running, worker: 9, control: control)
        }
        #expect(try await state(of: "win", in: supervisor) == .inProgress(step: .stopping, job: job))
        launcher.exit(9)
        await #expect(throws: CancellationError.self) { try await creation.value }
        await #expect(throws: ServiceError.unknownMachine(id), "a check-in after it") {
            try await supervisor.checkIn(id, worker: 9, control: control)
        }
    }

    // The delete comes after the failure, while the worker ends.
    @Test func deletingAFailingCreationDeletesIt() async throws {
        let supervisor = makeSupervisor()
        let (creation, id) = try await installingWindows(supervisor)
        store.setConsole(
            Self.startsSetup + "BdsDxe: failed to start Boot0080 \"Windows Setup\" \(Self.setupPath): Not Found\r\n",
            of: id)
        try await eventually(every: .milliseconds(5)) { control.powerOffCount == 1 }

        let deletion = Task { try await supervisor.deleteMachine(named: "win") }
        try await Task.sleep(for: .milliseconds(200))
        launcher.exit(9)

        try await deletion.value
        await #expect(throws: CancellationError.self) { try await creation.value }
        #expect(try await supervisor.creations().isEmpty)
        #expect(await store.staged[id] == nil)
        #expect(try await events(of: id, in: supervisor).last == .deleted)
    }

    // The delete comes while the failure is recorded, after the cancel could change it.
    @Test func deletingACreationWhoseFailureIsBeingRecordedDeletesIt() async throws {
        let supervisor = makeSupervisor()
        let (creation, id) = try await installingWindows(supervisor)
        exitsOnPowerOff()
        await store.holdCreationUpdates()
        store.setConsole(
            Self.startsSetup + "BdsDxe: failed to start Boot0080 \"Windows Setup\" \(Self.setupPath): Not Found\r\n",
            of: id)
        try await eventually { await store.creationUpdatesHeld == 1 }

        let deletion = Task { try await supervisor.deleteMachine(named: "win") }
        try await Task.sleep(for: .milliseconds(100))
        await store.releaseCreationUpdates()

        try await deletion.value
        await #expect(throws: Self.cannotStartSetup) { try await creation.value }
        #expect(try await supervisor.creations().isEmpty)
        #expect(await store.staged[id] == nil)
        #expect(try await events(of: id, in: supervisor).last == .deleted)
    }

    @Test func cancellingAFinishedInstallBeforeItsWorkerExitsDiscardsIt() async throws {
        let supervisor = makeSupervisor()
        let (creation, id) = try await installingWindows(supervisor)
        try await supervisor.report(.stopped, detail: nil, for: id)
        try await eventually { try await state(of: "win", in: supervisor) == .inProgress(step: .finishing, job: nil) }

        creation.cancel()
        try await Task.sleep(for: .milliseconds(100))
        launcher.exit(9)

        await #expect(throws: CancellationError.self) { try await creation.value }
        #expect(await store.configurations[id] == nil)
        #expect(await store.staged.isEmpty)
        #expect(try await supervisor.creations().isEmpty)
        #expect(try await events(of: id, in: supervisor).last == .deleted)
    }

    @Test func deletingAnInstallingCreationReturnsOnceItsWorkerExited() async throws {
        let supervisor = makeSupervisor()
        let (creation, id) = try await installingWindows(supervisor)
        control.onPowerOff = { [launcher] in
            Task {
                try await Task.sleep(for: .milliseconds(200))
                launcher.exit(9)
            }
        }

        try await supervisor.deleteMachine(named: "win")

        #expect(!launcher.isRunning(9))
        #expect(await store.staged[id] == nil)
        #expect(try await supervisor.creations().isEmpty)
        await #expect(throws: CancellationError.self) { try await creation.value }
    }

    // Once its worker has ended, the delete alone keeps a creation it discards from other work.
    @Test func aCreationBeingDeletedIsNeitherListedResumedNorDeletedAgain() async throws {
        await store.record(MachineCreation(request: linuxRequest()))
        let supervisor = makeSupervisor()
        #expect(await supervisor.resumableCreations() == ["dev"])
        await store.holdDiscards()

        let deletion = Task { try await supervisor.deleteMachine(named: "dev") }
        try await eventually { await store.discardsHeld == 1 }

        #expect(await supervisor.resumableCreations().isEmpty)
        let resume = Task { try await supervisor.resumeCreation(named: "dev") }
        let again = Task { try await supervisor.deleteMachine(named: "dev") }
        try await Task.sleep(for: .milliseconds(100))
        await store.releaseDiscards()
        await #expect(throws: ServiceError.machineBeingDeleted("dev")) { try await resume.value }
        await #expect(throws: ServiceError.machineBeingDeleted("dev")) { try await again.value }
        try await deletion.value
        #expect(try await supervisor.creations().isEmpty)
    }

    @Test func aCreationCancelledBeforeItsWorkerChecksInForceQuitsIt() async throws {
        let supervisor = makeSupervisor()
        let creation = try createWindows(in: supervisor)
        let id = try await launchedWorker()

        creation.cancel()

        await #expect(throws: CancellationError.self) { try await creation.value }
        #expect(control.powerOffCount == 0, "it has no session to be asked on")
        #expect(launcher.forceTerminated == [9])
        #expect(
            try await forceQuits(id, in: supervisor) == ["osmatesd force-quit the worker, which had not checked in."])
        await #expect(throws: ServiceError.unknownMachine(id)) {
            try await supervisor.checkIn(id, worker: 9, control: control)
        }
    }

    // The supervisor's clock, which Setup's start is awaited on, stands still and the installation has hours: only the
    // worker's exit can end the creation.
    @Test(arguments: [false, true])
    func aWorkerThatDiesBeforeItChecksInFailsTheCreationAtOnce(installsMacOS: Bool) async throws {
        let clock = ManualClock()
        let supervisor = makeSupervisor(setupBootTimeout: .seconds(10), clock: clock)
        let creation =
            installsMacOS
            ? Task { try await supervisor.createMachine(Self.macRequest) } : try createWindows(in: supervisor)
        let id = try await launchedWorker()

        launcher.exit(9)

        await #expect(throws: ServiceError.installationFailed("The worker exited before it checked in.")) {
            try await creation.value
        }
        guard
            case .interrupted(.failed(let reason))? = try await supervisor.creations().first(where: { $0.id == id })?
                .state
        else {
            Issue.record("expected the creation interrupted by its failure")
            return
        }
        #expect(reason.description.contains("before it checked in"))
    }

    @Test func aMachineWhoseWorkerDiesBeforeItChecksInFails() async throws {
        let supervisor = makeSupervisor()
        let spec = Fixtures.spec()
        _ = try await supervisor.start(spec)

        launcher.exit(9)

        let status = try #require(try await supervisor.virtualMachines().first { $0.id == spec.id })
        #expect(status.state == .failed)
        #expect(status.detail == "The worker exited before it checked in.")
    }

    @Test func aFailedInstallEndsItsWorkerBeforeItIsInterrupted() async throws {
        let supervisor = makeSupervisor()
        let (creation, id) = try await installingWindows(supervisor)

        store.setConsole(
            Self.startsSetup + "BdsDxe: failed to start Boot0080 \"Windows Setup\" \(Self.setupPath): Not Found\r\n",
            of: id)

        try await eventually(every: .milliseconds(5)) { control.powerOffCount == 1 }
        #expect(try await state(of: "win", in: supervisor) == .inProgress(step: .stopping, job: nil))
        await #expect(throws: ServiceError.creationExists("win", interrupted: false)) {
            try await supervisor.resumeCreation(named: "win")
        }
        launcher.exit(9)
        await #expect(throws: Self.cannotStartSetup) { try await creation.value }
        #expect(
            try await state(of: "win", in: supervisor) == .interrupted(.failed(Self.cannotStartSetup.explanation)))
        #expect(await store.discardedInstallationFiles == [id], "the wrong file goes, and Resume takes another")
    }

    // MARK: - A restarted daemon

    @Test func refusesTheRejoinOfAnInstallationWhoseCreationIsGone() async throws {
        let supervisor = makeSupervisor()
        await supervisor.resume()
        let spec = Fixtures.spec(name: "gone")
        let assignment = MachineAssignment(
            spec: spec, lock: library.workerLock(of: spec.id), installation: MachineAssignment.Installation())

        await #expect(throws: ServiceError.installationEnded("gone's creation ended")) {
            try await supervisor.rejoin(assignment, state: .running, worker: 9, control: control)
        }
        #expect(try await supervisor.virtualMachines().isEmpty)
        #expect(try await supervisor.library().machines.isEmpty)
        #expect(try await supervisor.events(after: nil, of: nil, waiting: .zero).isEmpty)
    }

    @Test func refusesTheRejoinOfAFailedCreationsInstallation() async throws {
        let (id, assignment) = try await installationLeftBehind()
        var failed = try #require(await store.records[id])
        failed.failure = Explanation(problem: "Setup failed.")
        await store.record(failed)
        let restarted = makeSupervisor(rejoinGrace: .seconds(10))
        await restarted.resume()

        await #expect(throws: ServiceError.installationEnded("win's creation failed: Setup failed")) {
            try await restarted.rejoin(assignment, state: .running, worker: 9, control: control)
        }
        #expect(try await restarted.virtualMachines().isEmpty)
        #expect(try await restarted.events(after: nil, of: id.description, waiting: .zero).isEmpty)
    }

    // A resume claims its creation while it checks the space for the restore image it downloads again.
    @Test func refusesTheRejoinOfAnInstallationAResumeClaimed() async throws {
        let creation = MachineCreation(
            request: Self.macRequest, phase: .install, failure: Explanation(problem: "The installer failed."))
        await store.record(creation)
        try secrets.store("secret", for: creation.id.description)
        let restarted = makeSupervisor(rejoinGrace: .seconds(10))
        await restarted.resume()
        await images.holdSizes()
        launcher.nextWorker = 10
        let resume = Task { try await restarted.resumeCreation(named: "mac") }
        try await eventually { await images.sizeQuestionsHeld == 1 }
        var spec = Fixtures.spec(name: "mac")
        spec.id = creation.id
        let assignment = MachineAssignment(
            spec: spec, lock: library.workerLock(of: creation.id), installation: MachineAssignment.Installation())

        await #expect(throws: ServiceError.installationEnded("a resume installs mac again")) {
            try await restarted.rejoin(assignment, state: .starting, worker: 9, control: control)
        }
        await images.releaseSizes()
        _ = try await launchedWorker()
        #expect(launcher.forceTerminated.isEmpty, "the resume's own worker runs on")
        resume.cancel()
        _ = try? await resume.value
    }

    @Test func refusesARejoinThatRacesADelete() async throws {
        let (id, assignment) = try await installationLeftBehind()
        let restarted = makeSupervisor(rejoinGrace: .seconds(10))
        await restarted.resume()
        bundleLock.holdQuestions()
        let rejoin = Task { try await restarted.rejoin(assignment, state: .running, worker: 9, control: control) }
        try await eventually(every: .milliseconds(5)) { bundleLock.questionsHeld == 1 }

        let deletion = Task { try await restarted.deleteMachine(named: "win") }
        try await eventually { try await state(of: "win", in: restarted) == .inProgress(step: .stopping, job: nil) }
        bundleLock.releaseQuestions()

        await #expect(throws: ServiceError.installationEnded("win's creation is being deleted")) {
            try await rejoin.value
        }
        try await deletion.value
        #expect(try await restarted.virtualMachines().isEmpty)
        #expect(try await events(of: id, in: restarted) == [.deleted])
        #expect(try await restarted.creations().isEmpty)
    }

    @Test func anInstallationStaysOneAcrossTwoRestarts() async throws {
        let (id, first) = try await installationLeftBehind()
        let installation = MachineAssignment.Installation()
        #expect(first.installation == installation)
        #expect(first.lock == library.workerLock(of: id))
        let record = try #require(await store.records[id])

        // The second daemon dies too, which its own launcher sees as the end of worker 9.
        let gone = FakeWorkerLauncher()
        let second = makeSupervisor(rejoinGrace: .seconds(10), launcher: gone)
        await second.resume()
        let renewed = try await second.rejoin(first, state: .running, worker: 9, control: control)
        #expect(renewed.installation == installation)
        gone.exit(9)
        try await eventually {
            guard case .interrupted? = try await state(of: "win", in: second) else { return false }
            return true
        }
        await store.record(record)

        let third = makeSupervisor(rejoinGrace: .seconds(10))
        await third.resume()
        let again = try await third.rejoin(renewed, state: .running, worker: 9, control: control)
        #expect(again.installation == installation)
        #expect(try await state(of: "win", in: third) == .inProgress(step: .installingWindows, job: nil))

        exitsOnPowerOff()
        try await third.deleteMachine(named: "win")
        await #expect(throws: ServiceError.installationEnded("win's creation ended")) {
            try await third.rejoin(again, state: .running, worker: 9, control: control)
        }
    }

    @Test func aReconnectToTheSameDaemonKeepsTheInstallation() async throws {
        let supervisor = makeSupervisor()
        let creation = try createWindows(in: supervisor)
        let id = try await launchedWorker()
        let assignment = try await supervisor.checkIn(id, worker: 9, control: control)
        #expect(assignment.installation == MachineAssignment.Installation())
        #expect(assignment.lock == library.workerLock(of: id))
        try await supervisor.report(.running, detail: nil, for: id)
        store.setConsole(Self.startsSetup, of: id)

        let renewed = try await supervisor.rejoin(assignment, state: .running, worker: 9, control: control)

        #expect(renewed == assignment)
        #expect(try await supervisor.virtualMachines().first { $0.id == id }?.workerProcessIdentifier == 9)
        try await Task.sleep(for: .milliseconds(300))
        try await supervisor.report(.stopped, detail: nil, for: id)
        launcher.exit(9)
        let machine = try await creation.value
        #expect(await store.configurations[id] == machine)
    }

    @Test func refusesAnotherWorkersRejoinOfAnInstallationItRuns() async throws {
        let supervisor = makeSupervisor(workerExit: .milliseconds(200))
        let creation = try createWindows(in: supervisor)
        let id = try await launchedWorker()
        let assignment = try await supervisor.checkIn(id, worker: 9, control: control)
        try await supervisor.report(.running, detail: nil, for: id)

        await #expect(throws: ServiceError.installationEnded("another worker installs win")) {
            try await supervisor.rejoin(assignment, state: .running, worker: 12, control: control)
        }
        #expect(try await supervisor.virtualMachines().first { $0.id == id }?.workerProcessIdentifier == 9)
        creation.cancel()
        _ = try? await creation.value
    }

    // The bundle's lock names the worker that installs.
    @Test func refusesTheRejoinOfAWorkerThatDoesNotHoldTheStagedFiles() async throws {
        let (id, assignment) = try await installationLeftBehind()
        let lock = library.workerLock(of: id)
        bundleLock.setHolder(21, at: lock)
        let restarted = makeSupervisor(rejoinGrace: .seconds(10))
        await restarted.resume()

        await #expect(throws: ServiceError.installationEnded("another worker installs win")) {
            try await restarted.rejoin(assignment, state: .running, worker: 9, control: control)
        }
        #expect(try await restarted.virtualMachines().isEmpty)
        #expect(try await events(of: id, in: restarted).isEmpty)

        bundleLock.setHolder(9, at: lock)
        _ = try await restarted.rejoin(assignment, state: .running, worker: 9, control: control)
        #expect(try await state(of: "win", in: restarted) == .inProgress(step: .installingWindows, job: nil))
        exitsOnPowerOff()
        try await restarted.deleteMachine(named: "win")
    }

    @Test func theGraceEndForceQuitsAWorkerThatHoldsAStagedBundle() async throws {
        let pending = MachineCreation(request: Self.windowsRequest, phase: .install)
        var older = Self.windowsRequest
        older.name = "old"
        let failed = MachineCreation(request: older, phase: .install, failure: Explanation(problem: "Setup failed."))
        await store.record(pending)
        await store.record(failed)
        bundleLock.setHolder(21, at: library.workerLock(of: pending.id))
        bundleLock.setHolder(22, at: library.workerLock(of: failed.id))
        let supervisor = makeSupervisor(rejoinGrace: .milliseconds(50))

        await supervisor.resume()

        try await eventually { try await state(of: "win", in: supervisor) == .interrupted(.installerStopped) }
        #expect(Set(launcher.forceTerminated) == [21, 22])
        #expect(
            try await forceQuits(pending.id, in: supervisor) == [
                "osmatesd force-quit a worker that still held win's staged files."
            ])
        #expect(try await forceQuits(failed.id, in: supervisor).count == 1)
        #expect(
            try await state(of: "old", in: supervisor) == .interrupted(.failed(Explanation(problem: "Setup failed."))))
    }

    @Test func refusesARejoinWhileTheGraceEndEndsTheWorker() async throws {
        let pending = MachineCreation(request: Self.windowsRequest, phase: .install)
        await store.record(pending)
        let lock = library.workerLock(of: pending.id)
        bundleLock.setHolder(21, at: lock)
        bundleLock.holdQuestions()
        let supervisor = makeSupervisor(rejoinGrace: .milliseconds(50))
        await supervisor.resume()
        try await eventually(every: .milliseconds(5)) { bundleLock.questionsHeld == 1 }
        var spec = Fixtures.spec(name: "win")
        spec.id = pending.id
        let assignment = MachineAssignment(spec: spec, lock: lock, installation: MachineAssignment.Installation())

        let rejoin = Task { try await supervisor.rejoin(assignment, state: .running, worker: 21, control: control) }
        try await Task.sleep(for: .milliseconds(100))
        bundleLock.releaseQuestions()

        await #expect(throws: ServiceError.installationEnded("win's creation ended")) { try await rejoin.value }
        try await eventually { try await state(of: "win", in: supervisor) == .interrupted(.installerStopped) }
        #expect(launcher.forceTerminated == [21])
    }

    // The grace ends for a failed creation alone too, and Resume waits for its worker's end.
    @Test func theGraceEndForceQuitsAFailedCreationsWorker() async throws {
        let failed = MachineCreation(
            request: Self.windowsRequest, phase: .install, failure: Explanation(problem: "Setup failed."))
        await store.record(failed)
        bundleLock.setHolder(22, at: library.workerLock(of: failed.id))
        bundleLock.holdQuestions()
        let supervisor = makeSupervisor(rejoinGrace: .milliseconds(50))
        await supervisor.resume()
        try await eventually(every: .milliseconds(5)) { bundleLock.questionsHeld == 1 }

        let resume = Task { try await supervisor.resumeCreation(named: "win") }
        try await Task.sleep(for: .milliseconds(100))
        bundleLock.releaseQuestions()

        await #expect(throws: ServiceError.creationExists("win", interrupted: false)) { try await resume.value }
        try await eventually(every: .milliseconds(5)) { launcher.forceTerminated == [22] }
        #expect(
            try await forceQuits(failed.id, in: supervisor) == [
                "osmatesd force-quit a worker that still held win's staged files."
            ])
        #expect(
            try await state(of: "win", in: supervisor) == .interrupted(.failed(Explanation(problem: "Setup failed."))))
    }

    @Test func deletingAnInterruptedCreationEndsTheWorkerThatHoldsIt() async throws {
        let creation = MachineCreation(
            request: Self.windowsRequest, phase: .install, failure: Explanation(problem: "Setup failed."))
        await store.record(creation)
        bundleLock.setHolder(21, at: library.workerLock(of: creation.id))
        let quitBeforeDiscard = Seen()
        await store.onDiscard { [launcher] _ in quitBeforeDiscard.see(!launcher.isRunning(21)) }
        let supervisor = makeSupervisor()

        try await supervisor.deleteMachine(named: "win")

        #expect(launcher.forceTerminated == [21])
        #expect(quitBeforeDiscard.wasSeen == true)
        #expect(try await supervisor.creations().isEmpty)
    }

    @Test func resumingAnInstallEndsAnOldWorkerBeforeItRestages() async throws {
        let creation = MachineCreation(
            request: Self.windowsRequest, phase: .install,
            installationFile: InstallationFileRecord(name: "Win11_Arm64.iso", size: 3), mediaStaged: true,
            failure: Explanation(problem: "Setup failed."),
            windowsSetup: WindowsSetup.pinned(in: WindowsMediaSamples.microsoft26300))
        await store.record(
            creation, received: [store.stagingBundle(for: creation.id).installationMedia: Data("ISO".utf8)])
        try secrets.store("secret", for: creation.id.description)
        bundleLock.setHolder(21, at: library.workerLock(of: creation.id))
        let quitBeforeRestage = Seen()
        await store.onDiscard { [launcher] _ in quitBeforeRestage.see(!launcher.isRunning(21)) }
        launcher.nextWorker = 10
        let supervisor = makeSupervisor()

        let resume = Task { try await supervisor.resumeCreation(named: "win") }

        _ = try await launchedWorker()
        #expect(launcher.forceTerminated == [21])
        #expect(quitBeforeRestage.wasSeen == true)
        #expect(await store.restaged == [creation.id])
        resume.cancel()
        _ = try? await resume.value
    }

    @Test func refusesACheckInOrRejoinWithoutAProcess() async throws {
        let supervisor = makeSupervisor()
        let spec = Fixtures.spec()
        _ = try await supervisor.start(spec)
        let refusal = ServiceError.invalidInput("0 is not the process identifier of a worker.")

        await #expect(throws: refusal) { try await supervisor.checkIn(spec.id, worker: 0, control: control) }
        await #expect(throws: refusal) {
            try await supervisor.rejoin(MachineAssignment(spec: spec), state: .running, worker: 0, control: control)
        }
        #expect(!launcher.isRunning(0))
    }
}
