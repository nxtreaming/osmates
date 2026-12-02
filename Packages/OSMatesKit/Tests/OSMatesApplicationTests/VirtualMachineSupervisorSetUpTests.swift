import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

// ADR-0080: a macOS creation of macOS 27 or later boots once more before it joins the library.
extension VirtualMachineSupervisorTests {
    // The creation's install worker has quit, and the set-up's is launched.
    func installedMacOS(
        _ request: MachineRequest = macOSRequest, in supervisor: VirtualMachineSupervisor
    ) async throws -> (Task<MachineConfiguration, any Error>, VirtualMachineID) {
        let creation = Task { try await supervisor.createMachine(request) }
        let id = try await launchedWorker()
        _ = try await supervisor.checkIn(id, worker: 9, control: control)
        try await finishInstalling(id, in: supervisor)
        try await eventually(every: .milliseconds(5)) { launcher.launched.count == 2 }
        return (creation, id)
    }

    // What a daemon that died during a set-up leaves, with the set-up worker's assignment as it rejoins.
    func setUpLeftBehind(at step: CreationStep = .installingGuestAgent) async throws
        -> (id: VirtualMachineID, assignment: MachineAssignment)
    {
        let gone = FakeWorkerLauncher()
        let first = makeSupervisor(workerExit: .milliseconds(10), launcher: gone)
        let creation = Task { try await first.createMachine(Self.macOSRequest) }
        let id = try await launchedWorker(by: gone)
        _ = try await first.checkIn(id, worker: 9, control: control)
        try await finishInstalling(id, in: first, launcher: gone)
        try await eventually(every: .milliseconds(5)) { gone.launched.count == 2 }
        var assignment = try await first.checkIn(id, worker: 10, control: control)
        try await first.report(.running, detail: nil, for: id)
        try await first.reportStep(step, for: id)
        assignment.installation?.setUpStep = step
        let record = try #require(await store.records[id])
        let staged = try #require(await store.staged[id])
        creation.cancel()
        _ = try? await creation.value
        await store.record(record)
        _ = try await store.stage(staged)
        try secrets.store("secret", for: id.description)
        return (id, assignment)
    }

    @Test func aMacOSCreationJoinsTheLibraryOnlyAfterItsSetUpStopped() async throws {
        let supervisor = makeSupervisor()
        let (creation, id) = try await installedMacOS(in: supervisor)

        #expect(await store.records[id]?.phase == .setUp)
        #expect(await store.configurations[id] == nil)
        #expect(await store.staged[id] != nil)
        #expect(try await state(of: "mac", in: supervisor) == .inProgress(step: .startingMacOS, job: nil))
        let assignment = try await supervisor.checkIn(id, worker: 10, control: control)
        try await supervisor.report(.running, detail: nil, for: id)
        try await supervisor.reportStep(.installingGuestAgent, for: id)
        try await eventually {
            try await state(of: "mac", in: supervisor) == .inProgress(step: .installingGuestAgent, job: nil)
        }
        try await supervisor.reportStep(.finishing, for: id)
        try await supervisor.report(.stopped, detail: nil, for: id)
        try await Task.sleep(for: .milliseconds(200))
        #expect(await store.configurations[id] == nil, "the set-up's worker still runs")
        launcher.exit(10)

        let machine = try await creation.value
        #expect(await store.configurations[id] == machine)
        #expect(await store.staged.isEmpty)
        let events = try await supervisor.events(after: nil, of: id.description, waiting: .zero).map(\.kind)
        #expect(Array(events.suffix(3)) == [.state(.running, detail: nil), .state(.stopped, detail: nil), .created])
        let user = machine.account.user
        #expect(
            assignment.spec.provisioning
                == GuestProvisioning(
                    fullName: user, user: user, password: "secret", enablesRemoteLogin: false,
                    locale: try MachineLibraryTests.macLocale()),
            "Remote Login stays off unless asked")
    }

    // Every set-up boot carries the options, which macOS reads on its first boot only.
    @Test func theSetUpBootCarriesTheAccountAndRemoteLogin() async throws {
        let supervisor = makeSupervisor()
        var request = Self.macOSRequest
        request.user = "ana"
        request.enablesRemoteLogin = true
        let (creation, id) = try await installedMacOS(request, in: supervisor)

        let assignment = try await setUpMacOS(id, in: supervisor)

        #expect(
            assignment.spec.provisioning
                == GuestProvisioning(
                    fullName: "ana", user: "ana", password: "secret", enablesRemoteLogin: true,
                    locale: try MachineLibraryTests.macLocale()))
        #expect(assignment.installation == MachineAssignment.Installation(setUpStep: .startingMacOS))
        #expect(assignment.lock == library.workerLock(of: id))
        guard case .macOS(let boot) = assignment.spec.boot else { throw TestFailure() }
        #expect(boot.restoreImage == nil, "macOS is installed")
        #expect(assignment.spec.network != nil && assignment.spec.display != nil)
        #expect(try await creation.value.account == GuestAccount(user: "ana", enablesRemoteLogin: true))
    }

    @Test func skipsTheSetUpForAnImageBeforeMacOS27() async throws {
        let restoreImages = FakeRestoreImageCatalog()
        var older = FakeRestoreImageCatalog.latest
        older.version = "26.6"
        restoreImages.setFile(older)
        let supervisor = VirtualMachineSupervisor(
            networks: networks, launcher: launcher,
            library: .fake(store: store, images: images, restoreImages: restoreImages, secrets: secrets),
            hostNetwork: FakeHostNetwork(), processes: processes, processIdentifier: 100, version: "1.0")
        var request = Self.macOSRequest
        request.password = nil
        request.installationFileName = "UniversalMac_26.6.ipsw"
        let file = try FakeHandedFiles.make(Data("IPSW".utf8), named: "UniversalMac_26.6.ipsw")
        let creation = Task { try await supervisor.createMachine(request, media: file) }
        let id = try await launchedWorker()
        _ = try await supervisor.checkIn(id, worker: 9, control: control)

        try await supervisor.report(.stopped, detail: "macOS is installed.", for: id)
        launcher.exit(9)

        _ = try await creation.value
        #expect(launcher.launched == [id], "no set-up boot")
        #expect(await store.configurations[id] != nil)
    }

    @Test func anAdoptedMacOSInstallGoesOnToItsSetUp() async throws {
        let gone = FakeWorkerLauncher()
        let first = makeSupervisor(workerExit: .milliseconds(10), launcher: gone)
        let creation = Task { try await first.createMachine(Self.macOSRequest) }
        let id = try await launchedWorker(by: gone)
        let assignment = try await first.checkIn(id, worker: 9, control: control)
        let record = try #require(await store.records[id])
        let staged = try #require(await store.staged[id])
        creation.cancel()
        _ = try? await creation.value
        await store.record(record)
        _ = try await store.stage(staged)
        try secrets.store("secret", for: id.description)
        let restarted = makeSupervisor()
        await restarted.resume()

        _ = try await restarted.rejoin(assignment, state: .starting, worker: 9, control: control)
        try await finishInstalling(id, in: restarted)
        let setUp = try await setUpMacOS(id, in: restarted, launches: 1)

        #expect(setUp.installation?.setUpStep == .startingMacOS)
        // The library drops the creation before osmatesd records the machine's creation.
        try await eventually {
            try await restarted.events(after: nil, of: id.description, waiting: .zero).last?.kind == .created
        }
        #expect(try await restarted.creations().isEmpty)
        #expect(await store.configurations[id]?.name == "mac")
    }

    @Test func adoptsASetUpWorkerThatRejoins() async throws {
        let (id, assignment) = try await setUpLeftBehind()
        let restarted = makeSupervisor()
        await restarted.resume()
        #expect(try await state(of: "mac", in: restarted) == .inProgress(step: .startingMacOS, job: nil))

        _ = try await restarted.rejoin(assignment, state: .running, worker: 10, control: control)
        try await restarted.reportStep(.finishing, for: id)
        try await restarted.report(.stopped, detail: nil, for: id)
        launcher.exit(10)

        try await eventually { try await restarted.creations().isEmpty }
        #expect(await store.configurations[id]?.name == "mac")
        #expect(launcher.launched.isEmpty, "nothing installs again")
    }

    // The set-up reached its last step and its guest stopped while no daemon ran: the rejoin says so.
    @Test func aRejoinCarriesTheSetUpsLastStep() async throws {
        let (id, assignment) = try await setUpLeftBehind(at: .finishing)
        let restarted = makeSupervisor()
        await restarted.resume()

        _ = try await restarted.rejoin(assignment, state: .stopped, worker: 10, control: control)
        launcher.exit(10)

        try await eventually { try await restarted.creations().isEmpty }
        #expect(await store.configurations[id]?.name == "mac")
    }

    // The guest stopped while the connection was down, and the report of the last step was lost with it.
    @Test func aRejoinOfTheSameDaemonCarriesTheSetUpsLastStep() async throws {
        let supervisor = makeSupervisor()
        let (creation, id) = try await installedMacOS(in: supervisor)
        var assignment = try await supervisor.checkIn(id, worker: 10, control: control)
        try await supervisor.report(.running, detail: nil, for: id)
        try await supervisor.reportStep(.installingGuestAgent, for: id)
        assignment.installation?.setUpStep = .finishing

        _ = try await supervisor.rejoin(assignment, state: .stopped, worker: 10, control: control)
        launcher.exit(10)

        #expect(try await creation.value.name == "mac")
        #expect(launcher.launched.count == 2)
    }

    // As a step a force-quit worker sent before it ended (ADR-0078).
    @Test func takesStepsOnlyFromTheSetUpsWorker() async throws {
        let supervisor = makeSupervisor()
        let (creation, id) = try await installedMacOS(in: supervisor)
        _ = try await supervisor.checkIn(id, worker: 10, control: control)
        try await supervisor.report(.running, detail: nil, for: id)
        try await supervisor.reportStep(.installingGuestAgent, for: id)

        try await supervisor.reportStep(.finishing, worker: 9, for: id)
        try await supervisor.report(.stopped, detail: nil, for: id)
        launcher.exit(10)

        try await expectInstallationFailed(
            creation, id: id, name: "mac", reason: "macOS stopped before its set-up finished.", in: supervisor)
    }

    // What the guest did not set reaches the committed machine, from the set-up's own worker alone (ADR-0125).
    @Test func theMachineKeepsWhatItsGuestDidNotSet() async throws {
        let supervisor = makeSupervisor()
        let (creation, id) = try await installedMacOS(in: supervisor)
        let locale = try MachineLibraryTests.macLocale()
        _ = try await supervisor.checkIn(id, worker: 10, control: control)
        try await supervisor.report(.running, detail: nil, for: id)

        try await supervisor.reportSetUp(MacOSLocale.NotSet(timeZone: locale.timeZone), worker: 9, for: id)
        let lacking = MacOSLocale.NotSet(keyboardLayouts: locale.keyboardLayouts)
        try await supervisor.reportSetUp(lacking, worker: 10, for: id)
        try await supervisor.reportStep(.finishing, for: id)
        try await supervisor.report(.stopped, detail: nil, for: id)
        launcher.exit(10)

        let machine = try await creation.value
        #expect(machine.source?.macOSLocale?.notSet == lacking, "the old worker's report counts for nothing")
        _ = try? await supervisor.reportSetUp(MacOSLocale.NotSet(timeZone: locale.timeZone), worker: 10, for: id)
        #expect(await store.configurations[id]?.source?.macOSLocale?.notSet == lacking, "a machine takes no more")
    }

    @Test func takesWhatTheGuestDidNotSetOnlyFromAMacOSSetUp() async throws {
        let supervisor = makeSupervisor()
        let spec = Fixtures.spec(name: "dev")
        _ = try await supervisor.start(spec)
        _ = try await supervisor.checkIn(spec.id, worker: 7, control: control)
        try await supervisor.report(.running, detail: nil, for: spec.id)

        await #expect(throws: ServiceError.self) {
            try await supervisor.reportSetUp(MacOSLocale.NotSet(timeZone: "Europe/London"), worker: 7, for: spec.id)
        }
    }

    @Test func aSetUpPastItsTimeFails() async throws {
        let supervisor = makeSupervisor(setUpTimeout: .seconds(1))
        exitsOnPowerOff(10)
        let (creation, id) = try await installedMacOS(in: supervisor)
        _ = try await supervisor.checkIn(id, worker: 10, control: control)
        try await supervisor.report(.running, detail: nil, for: id)

        try await expectInstallationFailed(
            creation, id: id, name: "mac", reason: "macOS was not set up in time.", in: supervisor)
        #expect(control.powerOffCount == 1)
    }

    @Test func aSetUpWithoutItsWorkerIsInterruptedAfterARestart() async throws {
        let (id, _) = try await setUpLeftBehind()
        let restarted = makeSupervisor(rejoinGrace: .milliseconds(50))

        await restarted.resume()

        #expect(await restarted.resumableCreations().isEmpty, "a set-up boots only on Resume")
        try await eventually { try await state(of: "mac", in: restarted) == .interrupted(.setUpStopped) }
        let events = try await restarted.events(after: nil, of: id.description, waiting: .zero)
        #expect(events.map(\.kind) == [.creationInterrupted(.setUpStopped)])
    }

    @Test func resumesASetUpWithoutInstallingAgain() async throws {
        let (id, _) = try await setUpLeftBehind()
        let restarted = makeSupervisor(rejoinGrace: .milliseconds(50))
        await restarted.resume()
        try await eventually { try await state(of: "mac", in: restarted) == .interrupted(.setUpStopped) }
        launcher.nextWorker = 10

        let resumed = Task { try await restarted.resumeCreation(named: "mac") }
        let assignment = try await setUpMacOS(id, in: restarted, launches: 1)

        guard case .macOS(let boot) = assignment.spec.boot else { throw TestFailure() }
        #expect(boot.restoreImage == nil)
        #expect(assignment.spec.provisioning?.password == "secret")
        #expect(assignment.installation?.setUpStep == .startingMacOS)
        #expect(try await resumed.value.name == "mac")
        #expect(await store.restaged.isEmpty, "macOS stays installed")
    }

    @Test func theSetUpsOwnShutdownIsNotAStopOnRequest() async throws {
        let supervisor = makeSupervisor()
        let (creation, id) = try await installedMacOS(in: supervisor)

        _ = try await setUpMacOS(id, in: supervisor)

        _ = try await creation.value
        #expect(control.stopCount == 0 && control.powerOffCount == 0, "nobody asked for the stop")
    }

    @Test func aGuestThatStopsBeforeTheSetUpFinishesFailsIt() async throws {
        let supervisor = makeSupervisor()
        let (creation, id) = try await installedMacOS(in: supervisor)

        _ = try await setUpMacOS(id, in: supervisor, stoppingAt: .installingGuestAgent)

        try await expectInstallationFailed(
            creation, id: id, name: "mac", reason: "macOS stopped before its set-up finished.", in: supervisor)
        #expect(await store.records[id]?.phase == .setUp, "Resume runs the set-up again")
    }

    @Test func aFailedSetUpFailsTheCreationWithItsReason() async throws {
        let supervisor = makeSupervisor()
        let (creation, id) = try await installedMacOS(in: supervisor)
        _ = try await supervisor.checkIn(id, worker: 10, control: control)
        try await supervisor.report(.running, detail: nil, for: id)

        try await supervisor.report(.failed, detail: "Terminal did not open", for: id)
        launcher.exit(10)

        try await expectInstallationFailed(
            creation, id: id, name: "mac", reason: "macOS could not be set up: Terminal did not open", in: supervisor)
    }

    // ADR-0104: the framework's limit or a full volume at the set-up boot fails it with osmatesd's words for the report.
    @Test(arguments: [StartFailure.machineLimit, .noRoom(volume: "Data", available: nil)])
    func aSetUpBootTheFrameworkRefusesFailsWithItsCause(_ cause: StartFailure) async throws {
        let supervisor = makeSupervisor()
        let (creation, id) = try await installedMacOS(in: supervisor)
        _ = try await supervisor.checkIn(id, worker: 10, control: control)

        try await supervisor.report(WorkerReport(.failed, detail: "refused", startFailure: cause, worker: 10), for: id)
        launcher.exit(10)

        let expected: ServiceError =
            cause == .machineLimit
            ? .macOSMachineLimit(machine: "mac", running: [], othersHoldSlots: true, canWait: false)
            : .volumeFilled(volume: "Data", purpose: .creation, creation: "mac", file: nil)
        await #expect(throws: expected) { try await creation.value }
        #expect(try await state(of: "mac", in: supervisor) == .interrupted(.failed(expected.explanation)))
        #expect(await store.records[id]?.phase == .setUp, "Resume runs the set-up again")
    }

    @Test func stoppingTheSetUpMachineFailsTheCreation() async throws {
        let supervisor = makeSupervisor()
        let (creation, id) = try await installedMacOS(in: supervisor)
        _ = try await supervisor.checkIn(id, worker: 10, control: control)
        try await supervisor.report(.running, detail: nil, for: id)
        try await supervisor.reportStep(.installingGuestAgent, for: id)

        try await supervisor.stop(id, force: false)
        try await supervisor.reportStep(.finishing, for: id)
        try await supervisor.report(.stopped, detail: nil, for: id)
        launcher.exit(10)

        #expect(control.stopCount == 1)
        try await expectInstallationFailed(
            creation, id: id, name: "mac", reason: "macOS was stopped before its set-up finished.", in: supervisor)
    }

    @Test func cancellingDuringTheSetUpDiscardsTheCreation() async throws {
        let supervisor = makeSupervisor()
        exitsOnPowerOff(10)
        let (creation, id) = try await installedMacOS(in: supervisor)
        _ = try await supervisor.checkIn(id, worker: 10, control: control)
        try await supervisor.report(.running, detail: nil, for: id)

        creation.cancel()

        await #expect(throws: CancellationError.self) { try await creation.value }
        #expect(control.powerOffCount == 1)
        #expect(await store.records.isEmpty)
        #expect(await store.staged.isEmpty)
        #expect(await store.configurations.isEmpty)
        #expect(secrets.keys.isEmpty)
        #expect(try await supervisor.creations().isEmpty)
    }

    // Only a set-up's worker reports steps, and a Windows creation boots once.
    @Test func aWindowsCreationIsUnchanged() async throws {
        let supervisor = makeSupervisor()
        let (creation, id) = try await installingWindows(supervisor)

        await #expect(throws: ServiceError.self) { try await supervisor.reportStep(.finishing, for: id) }
        try await supervisor.report(.stopped, detail: nil, for: id)
        launcher.exit(9)

        #expect(try await creation.value.operatingSystem == .windows)
        #expect(launcher.launched == [id])
    }
}
