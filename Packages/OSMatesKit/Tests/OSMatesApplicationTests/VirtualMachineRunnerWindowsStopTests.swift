import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesApplication

// The newest of a runner's reports to its window.
final class LatestReport: Sendable {
    private let latest = Mutex<MachineReport?>(nil)

    init(_ reports: AsyncStream<MachineReport>) {
        Task { [weak self] in
            for await report in reports {
                self?.latest.withLock { $0 = report }
            }
        }
    }

    var report: MachineReport? {
        latest.withLock { $0 }
    }
}

// A stop of a Windows machine on the engine waits while Windows works on its shutdown (ADR-0060).
extension VirtualMachineRunnerTests {
    static let updates19 = [
        FakeTextRecognizer.line("Working on updates 19%"), FakeTextRecognizer.line("Don't turn off your PC"),
    ]
    static let stopCode = [
        FakeTextRecognizer.line("Your device ran into a problem and needs to restart."),
        FakeTextRecognizer.line("Stop code: INACCESSIBLE BOOT DEVICE (0x7b)"),
    ]

    static func windowsTiming(
        stall: Duration = .seconds(2), cap: Duration = .seconds(30), lateAgentEvery: Duration = .seconds(60),
        restartReadWait: Duration = .milliseconds(300), screenReadWait: Duration = .seconds(1),
        restartQuickBoot: Duration = .seconds(180), shutdownWatch: Duration = .milliseconds(200)
    ) -> VirtualMachineRunner.Timing {
        VirtualMachineRunner.Timing(
            heartbeatInterval: .milliseconds(20), heartbeatTimeout: .milliseconds(200),
            agentLostAfter: .milliseconds(100), unresponsiveAfter: .milliseconds(200),
            shutDownRequestShown: .milliseconds(400), snapshotWait: .seconds(1), shutdownWatch: shutdownWatch,
            windowsShutdownStall: stall, windowsShutdownCap: cap, lateAgentEvery: lateAgentEvery,
            screenReadWait: screenReadWait, restartReadWait: restartReadWait, stopReadPause: .milliseconds(20),
            restartQuickBoot: restartQuickBoot, displayWake: .zero)
    }

    func windowsMachine(
        system: GuestOperatingSystem = .windows, recognizer: FakeTextRecognizer = FakeTextRecognizer(),
        timing: VirtualMachineRunner.Timing = windowsTiming(), installation: MachineAssignment.Installation? = nil,
        guestToolsDisc: URL? = nil, before start: @escaping @Sendable (FakeGuestAgent) -> Void = { _ in }
    ) async throws -> (VirtualMachineRunner, FakeMachine, Task<Void, Never>, FakeWorkerCoordinator) {
        var spec = spec
        spec.boot = .firmware(
            FirmwareBoot(
                code: URL(filePath: "/firmware/code.fd"), variables: URL(filePath: "/machine/nvram.bin"),
                processor: .standard))
        spec.guestSystem = system
        spec.display = DisplaySpec(width: 800, height: 600)
        if let guestToolsDisc {
            spec.guestToolsDisc = guestToolsDisc
            spec.setGuestTools(true)
        }
        let assignment = MachineAssignment(spec: spec, installation: installation)
        let coordinator = FakeWorkerCoordinator(assignment: assignment)
        let runner = VirtualMachineRunner(
            id: spec.id, worker: 77, coordinator: coordinator, engine: engine, hostNetwork: FakeHostNetwork(),
            retryDelays: [.milliseconds(1)],
            timing: timing, guestAgents: .success(FakeGuestAgent.packages), screenReader: recognizer,
            discImages: FakeDiscImages())
        engine.prepareGuest = { guest in
            guest.identity = FakeGuestAgent.identity(system: system)
            start(guest)
        }
        let made = engine.machines.count
        let run = Task { await runner.run(assignment) }
        try await eventually { coordinator.reportedStates == [.running] }
        let machine = try #require(engine.machines.dropFirst(made).first)
        return (runner, machine, run, coordinator)
    }

    // A guest whose disk sees writes until the task is cancelled.
    func keepWriting(_ machine: FakeMachine) -> Task<Void, any Error> {
        Task {
            var written: UInt64 = 0
            while !Task.isCancelled {
                written += 4096
                machine.setDiskWrites(written)
                try await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    func waitFor(
        _ coordinator: FakeWorkerCoordinator, sourceLocation: SourceLocation = #_sourceLocation,
        _ condition: @escaping (FakeWorkerCoordinator.Report) -> Bool
    ) async throws {
        try await eventually(timeout: .seconds(5), sourceLocation: sourceLocation) {
            coordinator.reports.contains(where: condition)
        }
    }

    static func isWaiting(_ work: ShutdownWait.Work) -> (FakeWorkerCoordinator.Report) -> Bool {
        { $0.state == .stopping && $0.shutdownWait?.work == work }
    }

    @Test(.timeLimit(.minutes(1))) func waitsForAWindowsThatTookTheShutdown() async throws {
        let (runner, machine, run, coordinator) = try await windowsMachine { $0.powerOffOutcome = .ignored }
        try await eventually { await runner.agentStatus().guest != nil }
        let writes = keepWriting(machine)
        defer { writes.cancel() }

        let stop = Task { await runner.shutDown(timeout: .seconds(1)) }
        try await waitFor(coordinator, Self.isWaiting(.shuttingDown))
        try await Task.sleep(for: .seconds(1))

        #expect(machine.stops == 0 && machine.stopRequests == 0)
        let waiting = try #require(coordinator.reports.last { $0.shutdownWait != nil })
        #expect(waiting.detail?.hasPrefix("Windows is still shutting down (less than a minute so far).") == true)
        machine.finish(with: .stopped)
        await stop.value
        await run.value
        #expect(coordinator.reports.last == .init(state: .stopped))
        #expect(!coordinator.reports.contains { $0.detail?.contains("power cut") == true })
    }

    @Test(.timeLimit(.minutes(1))) func showsTheUpdatePercent() async throws {
        let recognizer = FakeTextRecognizer(Self.updates19)
        let (runner, machine, run, coordinator) = try await windowsMachine(recognizer: recognizer) {
            $0.powerOffOutcome = .ignored
        }
        try await eventually { await runner.agentStatus().guest != nil }
        let writes = keepWriting(machine)
        defer { writes.cancel() }

        let stop = Task { await runner.shutDown(timeout: .seconds(1)) }
        try await waitFor(coordinator) { $0.shutdownWait?.percent == 19 }
        try await Task.sleep(for: .milliseconds(800))
        #expect(coordinator.reports.filter { $0.shutdownWait?.percent == 19 }.count == 1, "only when it changes")
        recognizer.answers = [.lines([FakeTextRecognizer.line("Working on updates 20%")])]
        try await waitFor(coordinator) { $0.shutdownWait?.percent == 20 }

        let report = try #require(coordinator.reports.last { $0.shutdownWait?.percent == 20 })
        #expect(report.shutdownWait?.work == .installingUpdates)
        #expect(report.detail?.hasPrefix("Windows is installing updates (20%, less than a minute so far).") == true)
        machine.finish(with: .stopped)
        await stop.value
        await run.value
    }

    @Test(.timeLimit(.minutes(1))) func cutsAShutdownWithoutProgress() async throws {
        let (runner, machine, run, coordinator) = try await windowsMachine { $0.powerOffOutcome = .ignored }
        try await eventually { await runner.agentStatus().guest != nil }

        await runner.shutDown(timeout: .seconds(1))
        await run.value

        #expect(machine.stops == 1)
        #expect(coordinator.reports.last == .init(state: .stopped, detail: VirtualMachineRunner.stallCut(.seconds(2))))
        #expect(
            VirtualMachineRunner.stallCut(.seconds(600))
                == "Windows showed no progress for 10 minutes while it shut down, so the machine was turned off as by "
                + "a power cut.")
    }

    @Test(.timeLimit(.minutes(1))) func cutsAtTheCap() async throws {
        let (runner, machine, run, coordinator) = try await windowsMachine(timing: Self.windowsTiming(cap: .seconds(3)))
        {
            $0.powerOffOutcome = .ignored
        }
        try await eventually { await runner.agentStatus().guest != nil }
        let writes = keepWriting(machine)
        defer { writes.cancel() }

        await runner.shutDown(timeout: .seconds(1))
        await run.value

        #expect(machine.stops == 1)
        #expect(coordinator.reports.last == .init(state: .stopped, detail: VirtualMachineRunner.capCut(.seconds(3))))
        #expect(
            VirtualMachineRunner.capCut(.seconds(7200))
                == "Windows was still shutting down after 2 hours, so the machine was turned off as by a power cut.")
    }

    // Progress is what the guest writes to its disks, and the percent of its update screen when it changes.
    @Test(.timeLimit(.minutes(1))) func keepsWaitingWhileTheDiskIsWritten() async throws {
        let stall = Duration.milliseconds(600)
        let (runner, machine, run, coordinator) = try await windowsMachine(timing: Self.windowsTiming(stall: stall)) {
            $0.powerOffOutcome = .ignored
        }
        try await eventually { await runner.agentStatus().guest != nil }
        let writes = keepWriting(machine)
        defer { writes.cancel() }

        let stop = Task { await runner.shutDown(timeout: .seconds(1)) }
        try await waitFor(coordinator, Self.isWaiting(.shuttingDown))
        try await Task.sleep(for: stall * 3)

        #expect(machine.stops == 0)
        machine.finish(with: .stopped)
        await stop.value
        await run.value
    }

    @Test(.timeLimit(.minutes(1))) func cutsAFlatUpdateScreenAtTheStall() async throws {
        let recognizer = FakeTextRecognizer([FakeTextRecognizer.line("Working on updates 40%")])
        let (runner, machine, run, coordinator) = try await windowsMachine(recognizer: recognizer) {
            $0.powerOffOutcome = .ignored
        }
        try await eventually { await runner.agentStatus().guest != nil }

        await runner.shutDown(timeout: .seconds(1))
        await run.value

        #expect(coordinator.reports.contains { $0.shutdownWait?.percent == 40 })
        #expect(machine.stops == 1)
        #expect(coordinator.reports.last == .init(state: .stopped, detail: VirtualMachineRunner.stallCut(.seconds(2))))
    }

    // A hold of the host never turns off a Windows at work, and neither clock runs meanwhile.
    @Test(.timeLimit(.minutes(1))) func keepsAHeldWindowsShutdownHeld() async throws {
        let (runner, machine, run, coordinator) = try await windowsMachine { $0.powerOffOutcome = .ignored }
        try await eventually { await runner.agentStatus().guest != nil }
        let writes = keepWriting(machine)

        let stop = Task { await runner.shutDown(timeout: .seconds(1)) }
        try await waitFor(coordinator, Self.isWaiting(.shuttingDown))
        writes.cancel()
        machine.emit(.paused(.volumeFull(path: "/Volumes/Data")))
        try await Task.sleep(for: .seconds(3))
        #expect(machine.stops == 0, "held past the stall")
        #expect(coordinator.reports.last?.detail?.contains("The machine is paused") == true)
        machine.emit(.resumed)
        try await Task.sleep(for: .milliseconds(800))
        #expect(machine.stops == 0, "the stall's clock stood still")
        await stop.value
        await run.value

        #expect(machine.stops == 1)
        #expect(coordinator.reports.last == .init(state: .stopped, detail: VirtualMachineRunner.stallCut(.seconds(2))))
    }

    @Test(.timeLimit(.minutes(1))) func holdsAPressedStopWhileTheUpdateScreenShows() async throws {
        let recognizer = FakeTextRecognizer([FakeTextRecognizer.line("Working on updates 40%")])
        let (runner, machine, run, coordinator) = try await windowsMachine(recognizer: recognizer) {
            $0.isReachable = false
        }
        machine.ignoreStopRequests()
        let writes = keepWriting(machine)
        defer { writes.cancel() }

        let stop = Task { await runner.shutDown(timeout: .seconds(1)) }
        try await waitFor(coordinator) { $0.shutdownWait?.percent == 40 }
        try await Task.sleep(for: .seconds(1))

        #expect(machine.stops == 0 && machine.stopRequests == 1)
        #expect(coordinator.reports.contains(.init(state: .stopping, detail: "Pressing the power button.")))
        machine.finish(with: .stopped)
        await stop.value
        await run.value
    }

    @Test(.timeLimit(.minutes(1))) func pressesAgainOnceTheUpdateScreenIsGone() async throws {
        let recognizer = FakeTextRecognizer([FakeTextRecognizer.line("Working on updates 40%")])
        let (runner, machine, run, coordinator) = try await windowsMachine(recognizer: recognizer) {
            $0.isReachable = false
        }
        machine.ignoreStopRequests()

        let stop = Task { await runner.shutDown(timeout: .seconds(1)) }
        try await waitFor(coordinator, Self.isWaiting(.installingUpdates))
        recognizer.answers = [.lines([FakeTextRecognizer.line("Shutting down")])]
        await stop.value
        await run.value

        #expect(machine.stopRequests == 2 && machine.stops == 1)
        #expect(coordinator.reports.contains(.init(state: .stopping, detail: VirtualMachineRunner.pressingAgain)))
        #expect(coordinator.reports.last == Self.turnedOff(after: "1 second"))
    }

    // A read that fails, or outlasts Vision's deadline, tells nothing of the screen.
    @Test(.timeLimit(.minutes(1))) func keepsAPressedWaitThroughAFailedRead() async throws {
        let recognizer = FakeTextRecognizer([FakeTextRecognizer.line("Working on updates 40%")])
        let (runner, machine, run, coordinator) = try await windowsMachine(recognizer: recognizer) {
            $0.isReachable = false
        }
        machine.ignoreStopRequests()
        let writes = keepWriting(machine)
        defer { writes.cancel() }

        let stop = Task { await runner.shutDown(timeout: .seconds(1)) }
        try await waitFor(coordinator, Self.isWaiting(.installingUpdates))
        let reads = recognizer.reads
        recognizer.answers = [.failure]
        try await eventually { recognizer.reads >= reads + 2 }
        try await Task.sleep(for: .milliseconds(300))

        #expect(machine.stopRequests == 1 && machine.stops == 0)
        #expect(!coordinator.reports.contains(.init(state: .stopping, detail: VirtualMachineRunner.pressingAgain)))
        machine.finish(with: .stopped)
        await stop.value
        await run.value
    }

    // Windows restarts in its update work; the blank and firmware frames after the restart do not end the wait.
    @Test(.timeLimit(.minutes(1))) func readsTheScreenAgainAfterARestartInAPressedWait() async throws {
        let watch = Duration.seconds(1)
        let updates = FakeTextRecognizer.Answer.lines([FakeTextRecognizer.line("Working on updates 40%")])
        let recognizer = FakeTextRecognizer(answers: [updates])
        let (runner, machine, run, coordinator) = try await windowsMachine(
            recognizer: recognizer, timing: Self.windowsTiming(shutdownWatch: watch)
        ) { $0.isReachable = false }
        machine.ignoreStopRequests()
        let writes = keepWriting(machine)
        defer { writes.cancel() }

        let stop = Task { await runner.shutDown(timeout: .seconds(1)) }
        try await waitFor(coordinator, Self.isWaiting(.installingUpdates))
        let reads = recognizer.reads
        recognizer.answers = [.lines([])]
        for _ in 0..<300 where recognizer.reads == reads {
            try await Task.sleep(for: .milliseconds(10))
        }
        // Halfway between the read without the update screen and the next.
        try await Task.sleep(for: watch / 2)
        // The restart's last frame, a firmware frame, the update screen again, and then none.
        recognizer.answers = [.lines([]), .lines([]), updates, .lines([])]
        let restarted = recognizer.reads
        machine.emit(.restarted(lastScreen: Data([0x89, 0x50])))
        for _ in 0..<500 where recognizer.reads < restarted + 3 {
            try await Task.sleep(for: .milliseconds(10))
        }

        // The read before the restart and the firmware frame after it are not two in a row.
        #expect(machine.stopRequests == 1)
        await stop.value
        await run.value

        #expect(machine.stopRequests == 2 && machine.stops == 1)
        #expect(coordinator.reports.contains(.init(state: .stopping, detail: VirtualMachineRunner.pressingAgain)))
        #expect(coordinator.reports.last == Self.turnedOff(after: "1 second"))
    }

    // A pressed stop whose guest restarts took the press, and waits as Windows' update work does.
    @Test(.timeLimit(.minutes(1))) func waitsForAWindowsThatRestartsInAPressedStop() async throws {
        let (runner, machine, run, coordinator) = try await windowsMachine { $0.isReachable = false }
        machine.ignoreStopRequests()
        let writes = keepWriting(machine)
        defer { writes.cancel() }

        let stop = Task { await runner.shutDown(timeout: .seconds(1)) }
        try await waitFor(coordinator) { $0.detail == "Pressing the power button." }
        machine.emit(.restarted(lastScreen: Data([0x89, 0x50])))
        try await waitFor(coordinator, Self.isWaiting(.shuttingDown))
        await stop.value
        await run.value

        #expect(machine.stopRequests == 2 && machine.stops == 1)
        #expect(coordinator.reports.contains(.init(state: .stopping, detail: VirtualMachineRunner.pressingAgain)))
        #expect(coordinator.reports.last == Self.turnedOff(after: "1 second"))
    }

    // A Windows the host held before the stop is read once: its update work keeps it, as in a wait.
    @Test(.timeLimit(.minutes(1))) func readsTheScreenOfAWindowsHeldBeforeTheStop() async throws {
        let recognizer = FakeTextRecognizer([FakeTextRecognizer.line("Working on updates 40%")])
        let (runner, machine, run, coordinator) = try await windowsMachine(recognizer: recognizer) {
            $0.isReachable = false
        }
        machine.ignoreStopRequests()
        machine.emit(.paused(.volumeFull(path: "/Volumes/Data")))
        try await waitFor(coordinator) { $0.state == .paused }

        let stop = Task { await runner.shutDown(timeout: .seconds(1)) }
        try await waitFor(coordinator) { $0.state == .stopping && $0.shutdownWait?.percent == 40 }
        #expect(machine.stops == 0)
        let writes = keepWriting(machine)
        defer { writes.cancel() }
        machine.emit(.resumed)
        try await Task.sleep(for: .seconds(1))

        #expect(machine.stops == 0)
        machine.finish(with: .stopped)
        await stop.value
        await run.value
    }

    @Test(.timeLimit(.minutes(1))) func turnsOffAHeldWindowsWithoutUpdateWork() async throws {
        let recognizer = FakeTextRecognizer([FakeTextRecognizer.line("Desktop")])
        let (runner, machine, run, coordinator) = try await windowsMachine(recognizer: recognizer) {
            $0.isReachable = false
        }
        machine.emit(.paused(.volumeFull(path: "/Volumes/Data")))
        try await waitFor(coordinator) { $0.state == .paused }

        await runner.shutDown(timeout: .seconds(1))
        await run.value

        #expect(recognizer.reads >= 1 && machine.stops == 1)
        #expect(coordinator.reports.contains(Self.turningPausedOff))
        #expect(coordinator.reports.last?.detail?.hasPrefix("The machine was paused, so it was turned off") == true)
    }

    @Test(
        .timeLimit(.minutes(1)),
        arguments: [
            FakeTextRecognizer.Answer.lines([FakeTextRecognizer.line("Desktop")]), .failure,
            .delayed(.seconds(5), [FakeTextRecognizer.line("Working on updates 40%")]),
        ])
    func cutsAPressedStopWithoutUpdateWork(_ answer: FakeTextRecognizer.Answer) async throws {
        let (runner, machine, run, coordinator) = try await windowsMachine(
            recognizer: FakeTextRecognizer(answers: [answer])
        ) { $0.isReachable = false }
        machine.ignoreStopRequests()

        await runner.shutDown(timeout: .seconds(1))
        await run.value

        #expect(machine.stopRequests == 1 && machine.stops == 1)
        #expect(coordinator.reports.last == Self.turnedOff(after: "1 second"))
    }

    @Test(.timeLimit(.minutes(1))) func givesALateAgentPowerOff() async throws {
        let (runner, machine, run, coordinator) = try await windowsMachine { $0.isReachable = false }
        machine.ignoreStopRequests()

        let stop = Task { await runner.shutDown(timeout: .seconds(5)) }
        try await waitFor(coordinator) { $0.detail == "Pressing the power button." }
        machine.guest.isReachable = true
        await stop.value
        await run.value

        #expect(machine.stopRequests == 1 && machine.guest.powerOffs == 1)
        #expect(coordinator.reports.suffix(2) == [Self.asking, .init(state: .stopped)])
    }

    @Test(.timeLimit(.minutes(1))) func repeatsPowerOffAtMostOnceAMinute() async throws {
        let every = Duration.milliseconds(500)
        let (runner, machine, run, _) = try await windowsMachine(
            timing: Self.windowsTiming(lateAgentEvery: every)
        ) { $0.powerOffOutcome = .ignored }
        try await eventually { await runner.agentStatus().guest != nil }
        let writes = keepWriting(machine)
        defer { writes.cancel() }

        let started = ContinuousClock.now
        let stop = Task { await runner.shutDown(timeout: .seconds(1)) }
        try await Task.sleep(for: .seconds(2))
        let powerOffs = machine.guest.powerOffs
        let elapsed = ContinuousClock.now - started
        machine.finish(with: .stopped)
        await stop.value
        await run.value

        #expect(powerOffs >= 2)
        #expect(powerOffs <= 1 + Int(elapsed / every))
    }

    // Windows can boot back to its desktop; a screen without English update work is not pressed meanwhile.
    @Test(.timeLimit(.minutes(1))) func asksTheAgentAgainAfterARestartInAnAcceptedStop() async throws {
        let every = Duration.seconds(3)
        let recognizer = FakeTextRecognizer()
        let (runner, machine, run, coordinator) = try await windowsMachine(
            recognizer: recognizer, timing: Self.windowsTiming(lateAgentEvery: every)
        ) { $0.powerOffOutcome = .ignored }
        try await eventually { await runner.agentStatus().guest != nil }
        let writes = keepWriting(machine)
        defer { writes.cancel() }

        let started = ContinuousClock.now
        let stop = Task { await runner.shutDown(timeout: .seconds(1)) }
        for _ in 0..<500 where machine.guest.powerOffs == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        machine.guest.isReachable = false
        machine.guest.disconnect()
        machine.emit(.restarted(lastScreen: Data([0x89, 0x50])))
        try await waitFor(coordinator, Self.isWaiting(.shuttingDown))
        for _ in 0..<500 where restartCounts(coordinator).isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        let reads = recognizer.reads
        for _ in 0..<500 where recognizer.reads < reads + 3 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(machine.stopRequests == 0)
        machine.guest.powerOffOutcome = .powersOff
        machine.guest.isReachable = true
        await stop.value
        await run.value

        #expect(machine.guest.powerOffs == 2)
        #expect(machine.stopRequests == 0 && machine.stops == 0)
        #expect(coordinator.reports.last == .init(state: .stopped))
        #expect(ContinuousClock.now - started >= every)
    }

    @Test(.timeLimit(.minutes(1))) func powerOffEndsAWait() async throws {
        let (runner, machine, run, coordinator) = try await windowsMachine { $0.powerOffOutcome = .ignored }
        try await eventually { await runner.agentStatus().guest != nil }
        let writes = keepWriting(machine)
        defer { writes.cancel() }

        let stop = Task { await runner.shutDown(timeout: .seconds(1)) }
        try await waitFor(coordinator, Self.isWaiting(.shuttingDown))
        await runner.powerOff()
        await stop.value
        await run.value

        #expect(machine.stops == 1)
        #expect(await runner.stopEndsWorker)
        #expect(coordinator.reports.last == .init(state: .stopped, detail: VirtualMachineRunner.poweredOff))
    }

    @Test(.timeLimit(.minutes(1))) func forceStopEndsAWait() async throws {
        let (runner, machine, run, coordinator) = try await windowsMachine { $0.powerOffOutcome = .ignored }
        try await eventually { await runner.agentStatus().guest != nil }
        let writes = keepWriting(machine)
        defer { writes.cancel() }

        let stop = Task { await runner.shutDown(timeout: .seconds(1)) }
        try await waitFor(coordinator, Self.isWaiting(.shuttingDown))
        await runner.forceStop()
        await stop.value
        await run.value

        #expect(machine.stops == 1)
        #expect(await !runner.stopEndsWorker)
        #expect(coordinator.reports.last == .init(state: .stopped))
    }

    @Test(.timeLimit(.minutes(1))) func reportsTheWaitAgainOnRejoin() async throws {
        let (runner, machine, run, coordinator) = try await windowsMachine { $0.powerOffOutcome = .ignored }
        try await eventually { await runner.agentStatus().guest != nil }
        let writes = keepWriting(machine)
        defer { writes.cancel() }

        let stop = Task { await runner.shutDown(timeout: .seconds(1)) }
        try await waitFor(coordinator, Self.isWaiting(.shuttingDown))
        let before = coordinator.reports.count
        await runner.rejoin()

        #expect(coordinator.rejoins.last?.state == .stopping)
        #expect(coordinator.reports.dropFirst(before).contains(where: Self.isWaiting(.shuttingDown)))
        machine.finish(with: .stopped)
        await stop.value
        await run.value
    }

    // The window's Shut Down: its notice stays while Windows shows its update work, then says the guest did not shut
    // down.
    @Test(.timeLimit(.minutes(1))) func keepsTheWindowsShutDownNoticeWhileUpdatesShow() async throws {
        let recognizer = FakeTextRecognizer([FakeTextRecognizer.line("Working on updates 5%")])
        let (runner, machine, run, _) = try await windowsMachine(recognizer: recognizer)
        machine.ignoreStopRequests()
        let latest = LatestReport(await runner.reports())

        try await runner.requestShutDown()
        try await Task.sleep(for: .milliseconds(900))
        #expect(latest.report?.isShutDownRequested == true)
        #expect(latest.report?.shutdownWait?.work == .installingUpdates)
        recognizer.answers = [.lines([])]
        try await eventually { latest.report?.isShutDownUnanswered == true }

        #expect(latest.report?.isShutDownRequested == false && latest.report?.shutdownWait == nil)
        #expect(latest.report?.state == .running)
        #expect(latest.report?.detail == VirtualMachineRunner.shutDownUnanswered)
        #expect(machine.stopRequests == 1)
        machine.finish(with: .stopped)
        await run.value
    }

    // A press still under way when the last request's notice ends is a request too (ADR-0072).
    @Test(.timeLimit(.minutes(1))) func aStopAfterAPressThatOutlastedTheLastNoticeWasAskedFor() async throws {
        let (runner, machine, run, coordinator) = try await windowsMachine()
        machine.ignoreStopRequests()
        try await runner.requestShutDown()
        machine.holdInput()
        let press = Task { try await runner.requestShutDown() }
        try await eventually {
            coordinator.reports.last == .init(state: .running, detail: VirtualMachineRunner.shutDownUnanswered)
        }

        machine.releaseInput()
        try await press.value
        machine.finish(with: .stopped)
        await run.value

        #expect(machine.stopRequests == 2)
        #expect(
            coordinator.reports.suffix(2) == [
                .init(state: .stopping, detail: VirtualMachineRunner.shutDownRequested), .init(state: .stopped),
            ])
    }

    // The press turns the display on first, with a pointer move of one pixel and back (ADR-0049).
    @Test(.timeLimit(.minutes(1))) func movesThePointerBeforeThePress() async throws {
        let (runner, machine, run, _) = try await windowsMachine()
        machine.ignoreStopRequests()

        try await runner.requestShutDown()

        #expect(
            machine.performed == [.move(to: DisplayPoint(x: 399, y: 300)), .move(to: DisplayPoint(x: 400, y: 300))])
        #expect(machine.stopRequests == 1)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test(.timeLimit(.minutes(1))) func linuxKeepsTheGrace() async throws {
        let recognizer = FakeTextRecognizer(Self.updates19)
        let (runner, machine, run, coordinator) = try await windowsMachine(system: .linux, recognizer: recognizer) {
            $0.powerOffOutcome = .unavailable
        }
        try await eventually { await runner.agentStatus().guest != nil }
        machine.ignoreStopRequests()

        await runner.shutDown(timeout: .seconds(1))
        await run.value

        #expect(machine.stopRequests == 1 && machine.performed.isEmpty)
        #expect(recognizer.reads == 0)
        #expect(coordinator.reports.last == Self.turnedOff(after: "1 second"))
    }

    // MARK: - Restarts

    func restart(_ machine: FakeMachine, times: Int, every pause: Duration = .milliseconds(30)) async throws {
        for _ in 0..<times {
            machine.emit(.restarted(lastScreen: Data([0x89, 0x50])))
            try await Task.sleep(for: pause)
        }
    }

    func restartCounts(_ coordinator: FakeWorkerCoordinator) -> [Int?] {
        coordinator.events.compactMap { if case .restarted(let count) = $0 { count } else { nil } }
    }

    func stopCodes(_ coordinator: FakeWorkerCoordinator) -> [WindowsStopCode] {
        coordinator.events.compactMap { if case .stopCodeShown(let code) = $0 { code } else { nil } }
    }

    static let inaccessibleBootDevice = WindowsStopCode(name: "INACCESSIBLE_BOOT_DEVICE", code: 0x7B)

    @Test(.timeLimit(.minutes(1))) func stopsAWindowsMachineThatRestartsFiveTimesBeforeItsAgent() async throws {
        let (_, machine, run, coordinator) = try await windowsMachine(recognizer: FakeTextRecognizer(Self.stopCode)) {
            $0.isReachable = false
        }

        try await restart(machine, times: 5)
        await run.value

        #expect(machine.stops == 1)
        #expect(restartCounts(coordinator) == [1, 2, 3, 4, 5])
        #expect(stopCodes(coordinator) == Array(repeating: Self.inaccessibleBootDevice, count: 5))
        #expect(
            coordinator.reports.last
                == .init(
                    state: .failed,
                    detail: "Windows restarted 5 times in a row, each within 3 minutes of starting, so OSMates turned "
                        + "it off. Its screen showed stop code 0x7B; vm events names it."))
    }

    // ADR-0117: an imported Windows that stops at 0x7B before its agent ever answered was not prepared.
    @Test(.timeLimit(.minutes(1))) func anImportThatStopsAt0x7BBeforeItsAgentIsToldOfThePreparation() async throws {
        let (_, machine, run, coordinator) = try await windowsMachine(
            recognizer: FakeTextRecognizer(Self.stopCode), guestToolsDisc: URL(filePath: "/machine/agent.iso")
        ) { $0.isReachable = false }

        try await restart(machine, times: 5)
        await run.value

        #expect(coordinator.reports.last?.state == .failed)
        #expect(coordinator.reports.last?.detail?.hasSuffix(AgentDisc.inaccessibleBootDeviceHint) == true)
    }

    // OSMates' cut is no stop the window's Shut Down asked for, and keeps the loop's detail (ADR-0072).
    @Test(.timeLimit(.minutes(1))) func aLoopDuringAShutDownRequestIsReportedAsALoop() async throws {
        var timing = Self.windowsTiming()
        timing.shutDownRequestShown = .seconds(30)
        let (runner, machine, run, coordinator) = try await windowsMachine(
            recognizer: FakeTextRecognizer(Self.stopCode), timing: timing
        ) { $0.isReachable = false }
        machine.ignoreStopRequests()
        try await runner.requestShutDown()

        try await restart(machine, times: 5)
        await run.value

        #expect(machine.stops == 1)
        #expect(!coordinator.reportedStates.contains(.stopping))
        #expect(coordinator.reports.last?.state == .failed)
        #expect(coordinator.reports.last?.detail?.hasPrefix("Windows restarted 5 times in a row") == true)
    }

    @Test(.timeLimit(.minutes(1))) func turnsOffAtOnceWhileTheReadIsSlow() async throws {
        let recognizer = FakeTextRecognizer(answers: [.delayed(.milliseconds(400), Self.stopCode)])
        let (_, machine, run, coordinator) = try await windowsMachine(
            recognizer: recognizer,
            timing: Self.windowsTiming(restartReadWait: .milliseconds(100), screenReadWait: .seconds(5))
        ) { $0.isReachable = false }

        try await restart(machine, times: 5)
        try await eventually { coordinator.reports.last?.state == .failed }

        #expect(machine.stops == 1)
        #expect(
            coordinator.reports.last?.detail?.hasSuffix(
                "Its screen was not read yet; vm events shows its stop code once it is.") == true)
        await run.value
        #expect(!stopCodes(coordinator).isEmpty, "a read that landed after its count")
    }

    @Test(.timeLimit(.minutes(1))) func countsAStopCodeAfterTheAgentAnswered() async throws {
        let (runner, machine, run, coordinator) = try await windowsMachine(
            recognizer: FakeTextRecognizer(Self.stopCode))
        try await eventually { await runner.agentStatus().guest != nil }

        try await restart(machine, times: 5)
        await run.value

        #expect(restartCounts(coordinator) == [1, 2, 3, 4, 5])
        #expect(coordinator.reports.last?.state == .failed)
    }

    @Test(.timeLimit(.minutes(1))) func doesNotCountUpdateRestarts() async throws {
        let (_, machine, run, coordinator) = try await windowsMachine(
            recognizer: FakeTextRecognizer(Self.updates19)
        ) { $0.isReachable = false }

        try await restart(machine, times: 6)
        try await eventually { restartCounts(coordinator).count == 6 }

        #expect(restartCounts(coordinator) == Array(repeating: 0, count: 6))
        #expect(machine.stops == 0)
        machine.finish(with: .stopped)
        await run.value
    }

    // Each restart comes twice the quick bound after the runner took the last one.
    @Test(.timeLimit(.minutes(1))) func doesNotCountLongBoots() async throws {
        let quickBoot = Duration.milliseconds(50)
        let (_, machine, run, coordinator) = try await windowsMachine(
            timing: Self.windowsTiming(restartQuickBoot: quickBoot)
        ) { $0.isReachable = false }

        for taken in 1...6 {
            try await Task.sleep(for: quickBoot * 2)
            machine.emit(.restarted(lastScreen: Data([0x89, 0x50])))
            try await eventually { restartCounts(coordinator).count == taken }
        }

        #expect(restartCounts(coordinator) == Array(repeating: 0, count: 6))
        machine.finish(with: .stopped)
        await run.value
    }

    @Test(.timeLimit(.minutes(1))) func recordsRestartsOfOtherGuestsWithoutACount() async throws {
        let recognizer = FakeTextRecognizer(Self.stopCode)
        let (_, machine, run, coordinator) = try await windowsMachine(system: .linux, recognizer: recognizer)

        try await restart(machine, times: 6)
        try await eventually { restartCounts(coordinator).count == 6 }

        #expect(restartCounts(coordinator) == Array(repeating: nil, count: 6))
        #expect(recognizer.reads == 0 && machine.stops == 0)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test(.timeLimit(.minutes(1))) func aLoopEndsAWaitingStop() async throws {
        let (runner, machine, run, coordinator) = try await windowsMachine(
            recognizer: FakeTextRecognizer(Self.stopCode)
        ) { $0.powerOffOutcome = .ignored }
        try await eventually { await runner.agentStatus().guest != nil }
        let writes = keepWriting(machine)
        defer { writes.cancel() }

        let stop = Task { await runner.shutDown(timeout: .seconds(1)) }
        try await waitFor(coordinator) { $0.state == .stopping && $0.shutdownWait != nil }
        try await restart(machine, times: 5)
        await stop.value
        await run.value

        #expect(machine.stops == 1)
        #expect(coordinator.reports.last?.state == .failed)
    }

    @Test(.timeLimit(.minutes(1))) func preparesTheRecognizerForWindowsOnly() async throws {
        let windows = FakeTextRecognizer()
        let (_, first, firstRun, _) = try await windowsMachine(recognizer: windows)
        try await eventually { windows.preparations == 1 }
        first.finish(with: .stopped)
        await firstRun.value

        let linux = FakeTextRecognizer()
        let (_, second, secondRun, _) = try await windowsMachine(system: .linux, recognizer: linux)
        second.finish(with: .stopped)
        await secondRun.value

        #expect(linux.preparations == 0)
    }

    // MARK: - Forced stops and the worker's end

    // A forced stop's and a creation's end alike (ADR-0063).
    @Test(.timeLimit(.minutes(1))) func powerOffStopsTheMachineWithoutAskingTheGuest() async throws {
        let (runner, machine, run, coordinator) = try await machineWithAnAgent()

        await runner.powerOff()
        await run.value

        #expect(machine.stops == 1 && machine.stopRequests == 0 && machine.guest.powerOffs == 0)
        #expect(
            coordinator.reports.suffix(2) == [
                .init(state: .stopping), .init(state: .stopped, detail: VirtualMachineRunner.poweredOff),
            ])
        Self.expectNothingAfterTheFinalReport(coordinator)
        #expect(await runner.stopEndsWorker)
    }

    @Test(.timeLimit(.minutes(1))) func forceStopKeepsTheWorker() async throws {
        let (runner, _, run, _) = try await machineWithAnAgent()

        await runner.forceStop()
        await run.value

        #expect(await !runner.stopEndsWorker)
    }

    // Force Quit's SIGTERM: the machine stops at once and osmatesd hears why.
    @Test(.timeLimit(.minutes(1))) func terminationTurnsTheMachineOffAndSaysWhy() async throws {
        let (runner, machine, run, coordinator) = try await machineWithAnAgent()

        await runner.terminate()
        await run.value

        #expect(machine.stops == 1 && machine.guest.powerOffs == 0)
        #expect(
            coordinator.reports.suffix(2) == [
                .init(state: .stopping), .init(state: .stopped, detail: VirtualMachineRunner.terminated),
            ], "a stop asked for, which an installation does not take for Setup's end (ADR-0072)")
        #expect(await runner.stopEndsWorker)
    }

    // The worker exits 10 seconds after SIGTERM whether osmatesd answered its reports or not.
    @Test(.timeLimit(.minutes(1))) func terminationStopsTheMachineBeforeItReports() async throws {
        let (runner, machine, run, coordinator) = try await machineWithAnAgent()
        coordinator.holdsReports = true

        let termination = Task { await runner.terminate() }
        try await eventually { machine.stops == 1 }
        coordinator.holdsReports = false
        await termination.value
        await run.value

        #expect(machine.stops == 1)
        #expect(
            coordinator.reports.suffix(2) == [
                .init(state: .stopping), .init(state: .stopped, detail: VirtualMachineRunner.terminated),
            ])
    }

    // Virtualization.framework's report when the machine's process exits before the framework hears the stop, as it
    // did for every forced stop at host load 107 to 138 on 2026-10-22.
    static let stoppedUnexpectedly = "Internal Virtualization error. The virtual machine stopped unexpectedly."

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func powerOffStopsAMachineWhoseEngineEndsTheStopAsAFailure(throwing: Bool) async throws {
        let (runner, machine, run, coordinator) = try await machineWithAnAgent()
        machine.endStops(failing: Self.stoppedUnexpectedly, throwing: throwing)

        await runner.powerOff()
        await run.value

        #expect(
            coordinator.reports.suffix(2) == [
                .init(state: .stopping), .init(state: .stopped, detail: VirtualMachineRunner.poweredOff),
            ])
        Self.expectNothingAfterTheFinalReport(coordinator)
    }

    @Test(.timeLimit(.minutes(1))) func forceStopStopsAMachineWhoseEngineEndsTheStopAsAFailure() async throws {
        let (runner, machine, run, coordinator) = try await machineWithAnAgent()
        machine.endStops(failing: Self.stoppedUnexpectedly, throwing: true)

        await runner.forceStop()
        await run.value

        #expect(coordinator.reports.last == .init(state: .stopped))
    }

    @Test(.timeLimit(.minutes(1))) func terminationOfAMachineWhoseEngineEndsTheStopAsAFailureSaysWhy() async throws {
        let (runner, machine, run, coordinator) = try await machineWithAnAgent()
        machine.endStops(failing: Self.stoppedUnexpectedly, throwing: true)

        await runner.terminate()
        await run.value

        #expect(coordinator.reports.last == .init(state: .stopped, detail: VirtualMachineRunner.terminated))
    }

    @Test(.timeLimit(.minutes(1))) func aShutdownCutThatTheEngineEndsAsAFailureStops() async throws {
        let (runner, machine, run, coordinator) = try await runningMachine { $0.isReachable = false }
        machine.ignoreStopRequests()
        machine.endStops(failing: Self.stoppedUnexpectedly, throwing: true)

        await runner.shutDown(timeout: .milliseconds(200))
        await run.value

        #expect(coordinator.reports.last == Self.turnedOff(after: "200 milliseconds"))
        Self.expectNothingAfterTheFinalReport(coordinator)
    }

    @Test(.timeLimit(.minutes(1))) func aMachineThatFailsWithoutAStopReportsTheFailure() async throws {
        let (_, machine, run, coordinator) = try await machineWithAnAgent()

        machine.finish(with: .failed(Self.stoppedUnexpectedly))
        await run.value

        #expect(coordinator.reports.last == .init(state: .failed, detail: Self.stoppedUnexpectedly))
    }

    @Test(.timeLimit(.minutes(1))) func terminationDuringAStopSaysWhy() async throws {
        let (runner, machine, run, coordinator) = try await machineWithAnAgent(.hangs)

        let stop = Task { await runner.shutDown(timeout: .seconds(5)) }
        try await waitFor(coordinator) { $0 == Self.asking }
        await runner.terminate()
        await stop.value
        await run.value

        #expect(machine.stops == 1)
        #expect(coordinator.reports.last == .init(state: .stopped, detail: VirtualMachineRunner.terminated))
    }
}
