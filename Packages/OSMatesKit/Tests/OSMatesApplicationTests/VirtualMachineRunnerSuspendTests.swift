import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// A suspend saves the machine into its suspension place and ends it suspended, never stopped; a resume reads the place
// and deletes it before the guest runs, and a quit suspends what can (ADR-0064).
@Suite(.timeLimit(.minutes(1))) struct VirtualMachineRunnerSuspendTests {
    let engine = FakeEngine()
    let suspensions = FakeSuspensionStore()
    let place = SuspensionFiles(url: URL(filePath: "/machines/win.osmate/suspended", directoryHint: .isDirectory))

    var spec: VirtualMachineSpec {
        var spec = Fixtures.spec(name: "win")
        spec.suspension = place.url
        return spec
    }

    func makeRunner(
        _ coordinator: FakeWorkerCoordinator, spec: VirtualMachineSpec,
        capacity: (@Sendable (URL) throws -> LibraryVolume)? = nil
    ) -> VirtualMachineRunner {
        VirtualMachineRunner(
            id: spec.id, worker: 77, coordinator: coordinator, engine: engine, hostNetwork: FakeHostNetwork(),
            retryDelays: [.milliseconds(1)],
            timing: VirtualMachineRunner.Timing(
                guestAgentWait: .seconds(10), heartbeatInterval: .milliseconds(20),
                heartbeatTimeout: .milliseconds(200), agentLostAfter: .milliseconds(100),
                unresponsiveAfter: .milliseconds(200), snapshotShownAfter: .seconds(30), snapshotWait: .seconds(1),
                suspendFlush: .milliseconds(300)),
            guestAgents: .success(FakeGuestAgent.packages), workerLog: { "worker log" }, capacity: capacity,
            suspensions: suspensions)
    }

    func running(
        _ spec: VirtualMachineSpec? = nil, capacity: (@Sendable (URL) throws -> LibraryVolume)? = nil,
        before start: @escaping @Sendable (FakeGuestAgent) -> Void = { _ in }
    ) async throws -> (VirtualMachineRunner, FakeMachine, Task<Void, Never>, FakeWorkerCoordinator) {
        let spec = spec ?? self.spec
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        let runner = makeRunner(coordinator, spec: spec, capacity: capacity)
        engine.prepareGuest = start
        let run = Task { await runner.run(MachineAssignment(spec: spec)) }
        try await eventually { coordinator.reportedStates == [.running] }
        let machine = try #require(engine.machines.last)
        return (runner, machine, run, coordinator)
    }

    static let saving = FakeWorkerCoordinator.Report(state: .stopping, detail: VirtualMachineRunner.savingToSuspend)

    @Test func suspendsAndReportsSuspended() async throws {
        let (runner, machine, run, coordinator) = try await running()
        try await eventually { await runner.agentStatus().guest != nil }

        let suspension = try await runner.suspend(keepingWindow: false)
        await run.value

        #expect(coordinator.reportedStates == [.running, .stopping, .suspended], "never stopped")
        #expect(coordinator.reports[1] == Self.saving)
        #expect(coordinator.workerReports.last?.suspension == suspension)
        #expect(suspension.bytes == FakeMachine.savedBytes && suspension.flushed)
        #expect(suspensions.suspensions[place.url] == suspension)
        #expect(machine.suspends == [place.staged.url], "saved under the staged name, then renamed")
        #expect(await runner.stopEndsWorker)
    }

    // A macOS machine's memory resumes with the tools share its run had (ADR-0093 point 13).
    @Test func recordsWhetherTheRunHadTheMacToolsShare() async throws {
        var spec = self.spec
        spec.guestTools = false
        let (runner, _, run, _) = try await running(spec)
        try await eventually { await runner.agentStatus().guest != nil }

        let suspension = try await runner.suspend(keepingWindow: false)
        await run.value

        #expect(suspension.guestTools == false)
        #expect(suspensions.suspensions[place.url]?.guestTools == false)
    }

    var recordingMac: VirtualMachineSpec {
        var spec = spec
        spec.boot = .macOS(MacOSBoot(hardwareModel: URL(filePath: "/hw"), auxiliaryStorage: URL(filePath: "/aux")))
        spec.display = DisplaySpec(width: 1920, height: 1200)
        spec.sound = SoundSettings(muted: false, microphone: true)
        spec.frameworkSound = FrameworkSound(plays: true, records: true)
        return spec
    }

    static let builtWithoutInput = FrameworkSound(plays: true, records: true, source: false)

    // The framework restores no other sink or source, so the resume takes the set the run was built with, its source
    // included: a run that records on a Mac without an input has none, and osmatesd hears so (ADR-0144 point 8). It
    // takes the run's network path too, which a blocked policy made the filter's (ADR-0086 decision 3).
    @Test func recordsTheRunsFrameworkSoundAsBuilt() async throws {
        engine.macHasInput = false
        var spec = recordingMac
        spec.egress = .blocked
        let (runner, _, run, coordinator) = try await running(spec)
        try await eventually { await runner.agentStatus().guest != nil }

        let suspension = try await runner.suspend(keepingWindow: false)
        await run.value

        #expect(suspension.frameworkSound == Self.builtWithoutInput)
        #expect(suspensions.suspensions[place.url]?.frameworkSound == Self.builtWithoutInput)
        #expect(suspensions.suspensions[place.url]?.networkPath == .filtered)
        #expect(coordinator.workerReports.first?.frameworkSound == Self.builtWithoutInput)
    }

    // A restarted osmatesd makes its record from the rejoin's spec, and hears the source from nothing else when the
    // state is unchanged (ADR-0144 points 3 and 8).
    @Test func rejoinsWithTheRunsFrameworkSoundAsBuilt() async throws {
        engine.macHasInput = false
        let (runner, machine, run, coordinator) = try await running(recordingMac)
        try await eventually { await runner.agentStatus().guest != nil }

        await runner.rejoin()

        #expect(coordinator.rejoins.last?.frameworkSound == Self.builtWithoutInput)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func flushesTheGuestsDisksFirstWithinItsBound() async throws {
        let (runner, machine, run, _) = try await running()
        try await eventually { await runner.agentStatus().guest != nil }
        machine.guest.holdsDiskFlushes = true

        let suspension = try await runner.suspend(keepingWindow: true)
        await run.value

        #expect(!suspension.flushed, "a flush that outlasts its bound is not waited for")
        #expect(suspensions.suspensions[place.url] != nil)
    }

    @Test func recordsAFlushThatAnswered() async throws {
        let (runner, machine, run, _) = try await running()
        try await eventually { await runner.agentStatus().guest != nil }

        let suspension = try await runner.suspend(keepingWindow: true)
        await run.value

        #expect(suspension.flushed && machine.guest.diskFlushes == 1)
    }

    @Test func skipsTheFlushWithoutAnAgent() async throws {
        let (runner, machine, run, _) = try await running(before: { $0.isReachable = false })

        let suspension = try await runner.suspend(keepingWindow: true)
        await run.value

        #expect(!suspension.flushed && machine.guest.diskFlushes == 0)
    }

    @Test func refusesToSuspendWithoutFreeSpace() async throws {
        let (runner, machine, run, coordinator) = try await running(capacity: { _ in
            LibraryVolume(name: "Macintosh HD", available: 256 << 20, free: 256 << 20)
        })

        await #expect(throws: ServiceError.self) { try await runner.suspend(keepingWindow: false) }

        #expect(machine.suspends.isEmpty && coordinator.reportedStates == [.running])
        #expect(await machine.isRunning)
        machine.finish(with: .stopped)
        await run.value
    }

    static let unsupported = "Apple Virtualization cannot save this machine's configuration"

    @Test func refusesToSuspendWhenSavingIsUnsupported() async throws {
        engine.memorySaving = .unsupported(Self.unsupported)
        let (runner, machine, run, coordinator) = try await running()

        do {
            _ = try await runner.suspend(keepingWindow: true)
            Issue.record("a machine whose memory cannot be saved suspended")
        } catch ServiceError.cannotSuspend(_, let reason) {
            #expect(reason == Self.unsupported)
        }
        #expect(machine.suspends.isEmpty && coordinator.reportedStates == [.running])
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func quitShutsDownWhenSavingIsUnsupported() async throws {
        engine.memorySaving = .unsupported(Self.unsupported)
        let (runner, machine, run, coordinator) = try await running(before: { $0.isReachable = false })

        try await runner.quit(.suspendElseShutDown)
        await run.value

        #expect(machine.suspends.isEmpty && machine.stopRequests == 1)
        #expect(coordinator.reportedStates.last == .stopped)
    }

    @Test func refusesWithoutASuspensionPlace() async throws {
        var spec = spec
        spec.suspension = nil
        let (runner, machine, run, _) = try await running(spec)

        do {
            _ = try await runner.suspend(keepingWindow: true)
            Issue.record("a machine without a place suspended")
        } catch ServiceError.cannotSuspend(_, let reason) {
            #expect(reason.contains("no place"))
        }
        #expect(machine.suspends.isEmpty)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func keepsRunningWhenTheSaveFails() async throws {
        let (runner, machine, run, coordinator) = try await running()
        machine.suspendFailure = TestFailure()

        await #expect(throws: ServiceError.self) { try await runner.suspend(keepingWindow: false) }

        #expect(coordinator.reports.suffix(2) == [Self.saving, .init(state: .running)])
        #expect(suspensions.staged.isEmpty && suspensions.suspensions.isEmpty)
        #expect(await machine.isRunning)
        machine.finish(with: .stopped)
        await run.value
        #expect(coordinator.reportedStates.last == .stopped)
    }

    @Test func keepsRunningWhenTheCommitFails() async throws {
        let (runner, machine, run, coordinator) = try await running()
        suspensions.commitFailure = TestFailure()

        await #expect(throws: ServiceError.self) { try await runner.suspend(keepingWindow: false) }

        #expect(coordinator.reportedStates.last == .running)
        #expect(await machine.isRunning)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func quitSuspendsAMachineThatCan() async throws {
        let (runner, machine, run, coordinator) = try await running()

        try await runner.quit(.suspendElseShutDown)
        await run.value

        #expect(machine.suspends.count == 1 && machine.stopRequests == 0)
        #expect(coordinator.reportedStates.last == .suspended)
    }

    // The person's hold of an agent's lease changes nothing for the quit; a run's clone kept for the person is
    // temporary, so it has no place for its memory and shuts down (ADR-0085).
    @Test(arguments: [false, true]) func quitWhileThePersonHoldsAnAgentsMachine(keptClone: Bool) async throws {
        var spec = spec
        if keptClone {
            spec.suspension = nil
        }
        let (runner, machine, run, coordinator) = try await running(spec, before: { $0.isReachable = false })
        _ = try await runner.beginControl(
            ControlState(VirtualMachineRunnerTests.lease, discardsOnReturn: keptClone))
        await runner.personTookControl()
        try await eventually { coordinator.events.contains(.personTookControl) }

        try await runner.quit(.suspendElseShutDown)
        await run.value

        #expect(machine.suspends.count == (keptClone ? 0 : 1) && machine.stopRequests == (keptClone ? 1 : 0))
        #expect(coordinator.reportedStates.last == (keptClone ? .stopped : .suspended))
    }

    @Test func quitShutsDownWithoutASuspensionPlace() async throws {
        var spec = spec
        spec.suspension = nil
        let (runner, machine, run, coordinator) = try await running(spec, before: { $0.isReachable = false })

        try await runner.quit(.suspendElseShutDown)
        await run.value

        #expect(machine.suspends.isEmpty && machine.stopRequests == 1)
        #expect(coordinator.reportedStates.last == .stopped)
    }

    @Test func quitShutsDownWhenTheSaveFails() async throws {
        let (runner, machine, run, coordinator) = try await running(before: { $0.isReachable = false })
        machine.suspendFailure = TestFailure()

        try await runner.quit(.suspendElseShutDown)
        await run.value

        #expect(machine.suspends.count == 1 && machine.stopRequests == 1)
        #expect(coordinator.reportedStates.last == .stopped)
    }

    @Test func quitStopsAtOnceWhilePausedForSpace() async throws {
        let (runner, machine, run, coordinator) = try await running(before: { $0.isReachable = false })
        let full = PauseReason.volumeFull(path: "/Volumes/Full/disk.img")
        machine.emit(.paused(full))
        try await eventually { coordinator.reportedStates.last == .paused }

        try await runner.quit(.suspendElseShutDown)
        await run.value

        #expect(machine.suspends.isEmpty && machine.stops == 1)
        #expect(coordinator.reportedStates.last == .stopped)
    }

    @Test func aStopWaitsForASaveInProgress() async throws {
        let (runner, machine, run, coordinator) = try await running()
        machine.holdSuspends()

        let suspend = Task { try await runner.suspend(keepingWindow: false) }
        try await eventually { machine.suspends.count == 1 }
        await runner.stop()
        machine.releaseSuspends()
        _ = try await suspend.value
        await run.value

        #expect(machine.stopRequests == 0)
        #expect(coordinator.reportedStates == [.running, .stopping, .suspended])
    }

    @Test func ignoresAgentSilenceWhileSaving() async throws {
        let (runner, machine, run, coordinator) = try await running()
        try await eventually { await runner.agentStatus().guest != nil }
        machine.holdSuspends()

        let suspend = Task { try await runner.suspend(keepingWindow: false) }
        try await eventually { machine.suspends.count == 1 }
        machine.guest.isReachable = false
        try await Task.sleep(for: .milliseconds(400))
        machine.releaseSuspends()
        _ = try await suspend.value
        await run.value

        #expect(!coordinator.events.contains(.agentLost))
    }

    @Test func resumesFromItsSuspensionAndDeletesItBeforeTheGuestRuns() async throws {
        var spec = spec
        spec.savedState = .suspension
        suspensions.place(
            place, holds: Suspension(savedAt: .now, hostBuild: nil, bytes: 1, flushed: true, networkPath: .direct))
        let (runner, machine, run, coordinator) = try await running(spec)

        #expect(machine.restoredFrom == place.url)
        #expect(machine.consumedSavedStates == 1 && suspensions.discards == [place.url])
        #expect(coordinator.events.contains(.resumedFromMemory(machine.restored)))
        try await eventually { !machine.guest.clockSettings.isEmpty }
        machine.finish(with: .stopped)
        await run.value
        _ = runner
    }

    // A spec file's suspension resumes on the path its record names, whatever the spec says: memory is never restored
    // across paths (ADR-0086 decision 3).
    @Test func resumesASuspensionOnThePathItsRecordNames() async throws {
        var spec = spec
        spec.savedState = .suspension
        suspensions.place(
            place, holds: Suspension(savedAt: .now, hostBuild: nil, bytes: 1, flushed: true, networkPath: .filtered))
        let (_, machine, run, _) = try await running(spec)
        #expect(machine.networkPath == .filtered)
        machine.finish(with: .stopped)
        await run.value
    }

    // Memory whose path is not known is not restored: the machine stays suspended (ADR-0086 decision 3).
    @Test func keepsASuspensionWhoseRecordCannotBeRead() async throws {
        var spec = spec
        spec.savedState = .suspension
        suspensions.place(place, holdsUnreadable: "suspension.json has no key networkPath")
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))

        await makeRunner(coordinator, spec: spec).run(MachineAssignment(spec: spec))

        #expect(engine.machines.isEmpty)
        #expect(coordinator.reportedStates == [.suspended])
        #expect(coordinator.workerReports.last?.restoreFailure?.contains("has no key networkPath") == true)
        #expect(suspensions.discards.isEmpty)
    }

    @Test func doesNotRunAMachineWhoseSuspensionCannotBeDeleted() async throws {
        var spec = spec
        spec.savedState = .suspension
        suspensions.place(
            place, holds: Suspension(savedAt: .now, hostBuild: nil, bytes: 1, flushed: true, networkPath: .direct))
        suspensions.discardFailure = TestFailure()
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))

        await makeRunner(coordinator, spec: spec).run(MachineAssignment(spec: spec))

        #expect(coordinator.reportedStates == [.failed])
        #expect(suspensions.suspensions[place.url] != nil)
    }

    @Test func keepsASuspensionWhoseMemoryDoesNotLoad() async throws {
        var spec = spec
        spec.savedState = .suspension
        let suspension = Suspension(savedAt: .now, hostBuild: nil, bytes: 1, flushed: true, networkPath: .direct)
        suspensions.place(place, holds: suspension)
        engine.restoreFailure = MachineRestoreFailure.notRestored("the processor differs")
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))

        await makeRunner(coordinator, spec: spec).run(MachineAssignment(spec: spec))

        #expect(coordinator.reportedStates == [.suspended])
        #expect(
            coordinator.workerReports.last?.restoreFailure?.contains("the processor differs") == true,
            "osmatesd boots the disk only when the update saved it")
        #expect(coordinator.workerReports.last?.suspension == suspension)
        #expect(coordinator.reports.last?.detail?.contains("the processor differs") == true)
        #expect(suspensions.suspensions[place.url] == suspension)
    }

    @Test func refusesAColdStartOverASuspension() async throws {
        let suspension = Suspension(savedAt: .now, hostBuild: nil, bytes: 1, flushed: true, networkPath: .direct)
        suspensions.place(place, holds: suspension)
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))

        await makeRunner(coordinator, spec: spec).run(MachineAssignment(spec: spec))

        #expect(engine.machines.isEmpty)
        #expect(
            coordinator.reports == [.init(state: .suspended, detail: VirtualMachineRunner.suspendedRefusal("win"))],
            "it stays suspended, so that a stop can discard it")
        #expect(coordinator.workerReports.last?.suspension == suspension)
    }

    // A record a later build no longer decodes still holds the machine's memory.
    @Test func refusesAColdStartOverASuspensionItCannotRead() async throws {
        suspensions.place(place, holdsUnreadable: "suspension.json has no key withoutNetwork")
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))

        await makeRunner(coordinator, spec: spec).run(MachineAssignment(spec: spec))

        #expect(engine.machines.isEmpty)
        let report = try #require(coordinator.reports.last)
        #expect(report.state == .suspended && coordinator.reports.count == 1)
        #expect(report.detail?.contains("has no key withoutNetwork") == true, "\(report.detail ?? "")")
        #expect(report.detail?.contains("Start it from its disk") == true, "\(report.detail ?? "")")
    }

    // ADR-0064 point 15: the staged folder goes, and the machine ends as the forced stop left it.
    @Test func aForcedStopDuringTheSaveEndsTheMachineStopped() async throws {
        let (runner, machine, run, coordinator) = try await running()
        machine.holdSuspends()

        let suspend = Task { try await runner.suspend(keepingWindow: false) }
        try await eventually { machine.suspends.count == 1 }
        await runner.powerOff()
        machine.releaseSuspends()
        await #expect(throws: ServiceError.self) { try await suspend.value }
        await run.value

        #expect(coordinator.reports.last == .init(state: .stopped, detail: VirtualMachineRunner.poweredOff))
        #expect(!coordinator.reportedStates.drop { $0 != .stopping }.contains(.running), "it does not run on")
        #expect(suspensions.staged.isEmpty && suspensions.suspensions.isEmpty)
        #expect(await runner.stopEndsWorker, "the failed suspend leaves the forced stop's end of the worker")
    }

    @Test func suspendsAMachineThePersonPausedWithoutAFlush() async throws {
        let (runner, machine, run, coordinator) = try await running()
        try await eventually { await runner.agentStatus().guest != nil }
        try await runner.pause()
        try await eventually { coordinator.reportedStates.last == .paused }

        let suspension = try await runner.suspend(keepingWindow: true)
        await run.value

        #expect(!suspension.flushed && machine.guest.diskFlushes == 0, "a held guest flushes nothing")
        #expect(coordinator.reportedStates.suffix(2) == [.stopping, .suspended])
    }

    @Test func aFailedSuspendLeavesAPausedMachinePaused() async throws {
        let (runner, machine, run, coordinator) = try await running()
        try await runner.pause()
        try await eventually { coordinator.reportedStates.last == .paused }
        machine.suspendFailure = TestFailure()

        await #expect(throws: ServiceError.self) { try await runner.suspend(keepingWindow: true) }

        let last = try #require(coordinator.reports.last)
        #expect(last.state == .paused && last.pauseReason == .person, "\(last)")
        #expect(suspensions.staged.isEmpty)
        #expect(await machine.isRunning)
        machine.finish(with: .stopped)
        await run.value
    }

    // A stop from osmatesd during the window's suspend still ends the worker when the save fails.
    @Test func aStopDuringAFailedWindowSuspendStillEndsTheWorker() async throws {
        let (runner, machine, run, _) = try await running(before: { $0.isReachable = false })
        machine.holdSuspends()
        machine.suspendFailure = TestFailure()

        let suspend = Task { try await runner.suspend(keepingWindow: true) }
        try await eventually { machine.suspends.count == 1 }
        await runner.stop()
        machine.releaseSuspends()
        await #expect(throws: ServiceError.self) { try await suspend.value }

        #expect(await runner.stopEndsWorker)
        await run.value
    }

    @Test func aWindowsSuspendKeepsTheWindow() async throws {
        let (runner, _, run, _) = try await running()

        _ = try await runner.suspend(keepingWindow: true)
        await run.value

        #expect(await !runner.stopEndsWorker)
    }

    @Test func reportsWhetherTheMachineCanSuspend() async throws {
        let (runner, machine, run, _) = try await running()
        var reports = await runner.reports().makeAsyncIterator()

        #expect(await reports.next()?.canSuspend == true)
        machine.finish(with: .stopped)
        await run.value
    }

    // ADR-0079 point 13: Virtualization.framework would never load the memory of a Linux guest that left its USB
    // controller without a driver.
    static let undriven = [GuestUSBController(address: "0000:00:0b.0")]

    @Test func refusesToSuspendAGuestWithoutItsUSBDriverBeforeSaving() async throws {
        engine.memorySaving = .whileGuestDrivesUSB
        let (runner, machine, run, coordinator) = try await running(before: { $0.usbControllersAnswer = Self.undriven })
        try await eventually { await runner.usbControllers == Self.undriven }

        do {
            _ = try await runner.suspend(keepingWindow: false)
            Issue.record("a guest without its USB driver suspended")
        } catch ServiceError.cannotSuspend(_, let reason) {
            #expect(reason == "\(SavedMemoryRefusal.controllersWithoutDriver(["0000:00:0b.0"]))")
        }

        #expect(machine.suspends.isEmpty && suspensions.suspensions.isEmpty && suspensions.staged.isEmpty)
        #expect(machine.guest.diskFlushes == 0, "nothing was flushed or held")
        #expect(coordinator.reportedStates == [.running])
        #expect(await machine.isRunning)
        #expect(await !runner.stopEndsWorker)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func quitShutsDownAGuestWithoutItsUSBDriver() async throws {
        engine.memorySaving = .whileGuestDrivesUSB
        let (runner, machine, run, coordinator) = try await running(before: { $0.usbControllersAnswer = Self.undriven })
        try await eventually { await runner.usbControllers == Self.undriven }

        try await runner.quit(.suspendElseShutDown)
        await run.value

        #expect(machine.suspends.isEmpty && suspensions.suspensions.isEmpty)
        #expect(machine.guest.powerOffs == 1, "shut down through the guest's agent")
        #expect(coordinator.reportedStates.last == .stopped)
    }

    // The guest is asked at the suspend, not only when its agent connected: a driver can come and go.
    @Test func suspendsAGuestThatDrivesItsUSBController() async throws {
        engine.memorySaving = .whileGuestDrivesUSB
        let (runner, machine, run, coordinator) = try await running(before: { $0.usbControllersAnswer = Self.undriven })
        try await eventually { await runner.usbControllers == Self.undriven }
        machine.guest.usbControllersAnswer = [GuestUSBController(address: "0000:00:0b.0", driver: "xhci_hcd")]

        _ = try await runner.suspend(keepingWindow: false)
        await run.value

        #expect(machine.suspends == [place.staged.url])
        #expect(coordinator.reportedStates == [.running, .stopping, .suspended])
        let answered = machine.guest.answered
        let asked = try #require(answered.lastIndex(of: "usb/controllers"))
        #expect(answered[asked...].contains("disk/flush"), "asked before the flush")
    }

    // The window offers Suspend once the guest's agent named every USB controller driven.
    @Test(arguments: [true, false]) func reportsWhetherAGuestThatNeedsItsUSBDriverCanSuspend(driven: Bool) async throws
    {
        engine.memorySaving = .whileGuestDrivesUSB
        let controllers = [GuestUSBController(address: "0000:00:0b.0", driver: driven ? "xhci_hcd" : nil)]
        let (runner, machine, run, _) = try await running(before: {
            $0.usbControllersAnswer = controllers
            $0.isReachable = false
        })
        var reports = await runner.reports().makeAsyncIterator()
        #expect(await reports.next()?.canSuspend == false, "not before its agent tells")

        machine.guest.isReachable = true
        try await eventually { await runner.usbControllers == controllers }
        var current = await runner.reports().makeAsyncIterator()
        #expect(await current.next()?.canSuspend == driven)
        machine.finish(with: .stopped)
        await run.value
    }

    static func suspendable(_ coordinator: FakeWorkerCoordinator) -> [Bool] {
        coordinator.events.compactMap { event in
            if case .suspendable(let can) = event { can } else { nil }
        }
    }

    // ADR-0111: osmatesd lists the window's answer from the worker's event, and again after a rejoin; a machine starts
    // unable to suspend, which is no news.
    @Test func recordsWhenItCanSuspend() async throws {
        engine.memorySaving = .whileGuestDrivesUSB
        let controllers = [GuestUSBController(address: "0000:00:0b.0", driver: "xhci_hcd")]
        let (runner, machine, run, coordinator) = try await running(before: {
            $0.usbControllersAnswer = controllers
            $0.isReachable = false
        })
        try await Task.sleep(for: .milliseconds(100))
        #expect(Self.suspendable(coordinator).isEmpty, "not before its agent tells")

        machine.guest.isReachable = true
        try await eventually { Self.suspendable(coordinator) == [true] }
        _ = await runner.suspendRefusal()
        #expect(Self.suspendable(coordinator) == [true], "once while the answer stays")

        await runner.rejoin()
        #expect(Self.suspendable(coordinator) == [true, true])
        machine.finish(with: .stopped)
        await run.value
    }

    // The engine picks the run's GPU as it builds the machine, and a run on the accelerated GPU saves no memory.
    @Test func learnsWhetherTheMemorySavesOnceTheMachineIsBuilt() async throws {
        engine.holdsStarts = true
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        let runner = makeRunner(coordinator, spec: spec)
        let run = Task { await runner.run(MachineAssignment(spec: spec)) }
        try await eventually { await runner.machine != nil }
        engine.holdsStarts = false
        let machine = try #require(engine.machines.last)
        machine.setMemorySaving(.unsupported(AcceleratedGraphics.memoryNotSaved))
        machine.releaseStart()
        try await eventually { coordinator.reportedStates == [.running] }

        #expect(await runner.suspendRefusal() == .unsupported(AcceleratedGraphics.memoryNotSaved))
        #expect(Self.suspendable(coordinator).last != true)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func recordsAMachineThatSavesItsMemoryFromItsStart() async throws {
        let (_, machine, run, coordinator) = try await running()
        #expect(Self.suspendable(coordinator) == [true])
        machine.finish(with: .stopped)
        await run.value

        let (_, other, otherRun, withoutPlace) = try await running(Fixtures.spec(name: "spec"))
        #expect(Self.suspendable(withoutPlace).isEmpty)
        other.finish(with: .stopped)
        await otherRun.value
    }

    // ADR-0091: a suspend the person chose, in the quit's question or through the setting, that fails keeps the machine
    // and the worker.
    @Test func aChosenSuspendThatFailsRunsOn() async throws {
        let (runner, machine, run, coordinator) = try await running()
        machine.suspendFailure = TestFailure()

        await #expect(throws: ServiceError.self) { try await runner.quit(.suspend) }

        #expect(coordinator.reportedStates.last == .running && machine.stopRequests == 0)
        #expect(await machine.isRunning)
        #expect(await !runner.stopEndsWorker)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func aChosenSuspendWhileUnableThrowsTheRefusal() async throws {
        var spec = spec
        spec.suspension = nil
        let (runner, machine, run, coordinator) = try await running(spec)

        do {
            try await runner.quit(.suspend)
            Issue.record("a machine without a place suspended")
        } catch ServiceError.cannotSuspend(_, let reason) {
            #expect(reason == SuspendRefusal.noPlace.description)
        }

        #expect(machine.suspends.isEmpty && machine.stopRequests == 0)
        #expect(coordinator.reportedStates == [.running])
        #expect(await !runner.stopEndsWorker)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func aChosenSuspendJoinsOneUnderWay() async throws {
        let (runner, machine, run, coordinator) = try await running()
        machine.holdSuspends()

        let windows = Task { try await runner.suspend(keepingWindow: true) }
        try await eventually { machine.suspends.count == 1 }
        let quit = Task { try await runner.quit(.suspend) }
        machine.releaseSuspends()
        _ = try await windows.value
        try await quit.value
        await run.value

        #expect(machine.suspends.count == 1, "one save")
        #expect(await runner.stopEndsWorker)
        #expect(coordinator.reportedStates.last == .suspended)
    }

    @Test func aChosenShutDownEndsTheWorker() async throws {
        let (runner, machine, run, coordinator) = try await running(before: { $0.isReachable = false })

        try await runner.quit(.shutDown)
        await run.value

        #expect(machine.suspends.isEmpty && machine.stopRequests == 1)
        #expect(suspensions.staged.isEmpty && suspensions.suspensions.isEmpty)
        #expect(coordinator.reportedStates.last == .stopped)
        #expect(await runner.stopEndsWorker)
    }

    // The quit dialog formats each refusal separately from the log and `vm suspend`.
    @Test func refusalsAreTyped() async throws {
        let full = PauseReason.volumeFull(path: "/Volumes/Full/disk.img")
        #expect(
            SuspendRefusal.noPlace.description
                == "it has no place for its memory, as a temporary machine, an installation or a spec without one")
        #expect(SuspendRefusal.starting.description == "it is still starting")
        #expect(SuspendRefusal.notRunning.description == "it is not running")
        #expect(
            SuspendRefusal.held(full).description == "it is paused: the volume holding /Volumes/Full/disk.img is full")
        #expect(SuspendRefusal.unsupported(Self.unsupported).description == Self.unsupported)
        #expect(SuspendRefusal.shuttingDown.description == "it is shutting down")
        #expect(
            SuspendRefusal.memoryRefused(.notToldByAgent).description == "\(SavedMemoryRefusal.notToldByAgent)")

        var placeless = spec
        placeless.suspension = nil
        let (unplaced, unplacedMachine, unplacedRun, _) = try await running(placeless)
        #expect(await unplaced.suspendRefusal() == .noPlace)
        unplacedMachine.finish(with: .stopped)
        await unplacedRun.value

        engine.holdsStarts = true
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        let starting = makeRunner(coordinator, spec: spec)
        let startingRun = Task { await starting.run(MachineAssignment(spec: spec)) }
        try await eventually { await starting.machine != nil }
        #expect(await starting.suspendRefusal() == .starting)
        engine.holdsStarts = false
        let started = try #require(engine.machines.last)
        started.releaseStart()
        try await eventually { coordinator.reportedStates == [.running] }
        #expect(await starting.suspendRefusal() == nil)
        started.emit(.paused(full))
        try await eventually { coordinator.reportedStates.last == .paused }
        #expect(await starting.suspendRefusal() == .held(full))
        started.finish(with: .stopped)
        await startingRun.value

        engine.memorySaving = .unsupported(Self.unsupported)
        let (unsupported, unsupportedMachine, unsupportedRun, _) = try await running()
        #expect(await unsupported.suspendRefusal() == .unsupported(Self.unsupported))
        unsupportedMachine.finish(with: .stopped)
        await unsupportedRun.value

        // Until its agent names every USB controller driven, a guest that needs the driver cannot suspend (ADR-0079).
        engine.memorySaving = .whileGuestDrivesUSB
        let (untold, untoldMachine, untoldRun, _) = try await running(before: {
            $0.usbControllersAnswer = Self.undriven
            $0.isReachable = false
        })
        #expect(await untold.suspendRefusal() == .memoryRefused(.notToldByAgent))
        untoldMachine.guest.isReachable = true
        try await eventually { await untold.usbControllers == Self.undriven }
        #expect(await untold.suspendRefusal() == .memoryRefused(.controllersWithoutDriver(["0000:00:0b.0"])))
        untoldMachine.guest.usbControllersAnswer = [GuestUSBController(address: "0000:00:0b.0", driver: "xhci_hcd")]
        #expect(await untold.suspendRefusal() == nil)
        untoldMachine.finish(with: .stopped)
        await untoldRun.value

        // A shutdown that waits for a snapshot leaves the machine running meanwhile (ADR-0053).
        engine.memorySaving = .supported
        let (stopping, stoppingMachine, stoppingRun, _) = try await running(before: { $0.isReachable = false })
        stoppingMachine.runWhileHeld()
        stoppingMachine.holdSnapshots()
        let snapshot = Task {
            try await stopping.snapshot(into: URL(filePath: "/tmp/snapshot"), includingMemory: false).isWhole
        }
        try await eventually { stoppingMachine.snapshots.count == 1 }
        let shutdown = Task { await stopping.shutDown(timeout: .milliseconds(300)) }
        try await eventually { await stopping.suspendRefusal() == .shuttingDown }
        stoppingMachine.releaseSnapshots()
        _ = try await snapshot.value
        await shutdown.value
        await stoppingRun.value
    }
}
