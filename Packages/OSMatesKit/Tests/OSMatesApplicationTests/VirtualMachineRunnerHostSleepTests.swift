import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// The runner's part in the Mac's sleep: the hold and its report, the clock at every wake, the pauses it outlasts and
// the ones that end it, the waits it stands still, the stops it waits for, and the network's one join (ADR-0109). The
// runner's clock moves only as a test moves it, so no limit a test does not exercise runs out on a loaded Mac, as the
// readiness check's and a stop's did.
@Suite(.timeLimit(.minutes(1))) struct VirtualMachineRunnerHostSleepTests {
    static let asleep = FakeWorkerCoordinator.Report(
        state: .paused, detail: PauseReason.hostAsleep.description, pauseReason: .hostAsleep)
    static let volumeFull = PauseReason.volumeFull(path: "/Volumes/Full/disk.img")

    let clock = ManualClock()

    func sleep(_ world: RunnerWorld) async {
        #expect(await world.runner.takeHostSleepHold() == .held)
        await world.runner.reportHostSleep()
    }

    // `duration` of the runner's time, 20 ms at a time, so that its loops go round as they would in it; held loops
    // wait on no clock.
    func pass(_ duration: Duration) async throws {
        var left = duration
        while left > .zero {
            let step = min(left, .milliseconds(20))
            clock.advance(by: step)
            left -= step
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test func reportsThePauseBeforeMacOSIsAnswered() async throws {
        let world = RunnerWorld(clock: clock)
        let (machine, run) = try await world.run()

        await sleep(world)

        #expect(world.coordinator.answeredReports.contains(Self.asleep))
        await world.runner.hostAwoke()
        try await eventually { world.coordinator.reports.last?.state == .running }
        machine.finish(with: .stopped)
        await run.value
    }

    // The machine reports its hold before the hold returns, and the run loop's report is the one waited for: its
    // answer comes once the test moves the clock past the coordinator's delay.
    @Test func waitsForTheLoopsPauseReport() async throws {
        let world = RunnerWorld(clock: clock)
        let (machine, run) = try await world.run()
        world.coordinator.clock = clock
        world.coordinator.reportDelay = .milliseconds(300)

        #expect(await world.runner.takeHostSleepHold() == .held)
        try await eventually { world.coordinator.reports.contains(Self.asleep) }
        #expect(!world.coordinator.answeredReports.contains(Self.asleep))
        let reported = Task { await world.runner.reportHostSleep() }
        try await drive(clock) { world.coordinator.answeredReports.contains(Self.asleep) }
        await reported.value

        #expect(world.coordinator.answeredReports.contains(Self.asleep))
        #expect(world.coordinator.reports.filter { $0.state == .paused } == [Self.asleep])
        world.coordinator.reportDelay = .zero
        await world.runner.hostAwoke()
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func setsTheClockAfterEveryWake() async throws {
        let world = RunnerWorld(clock: clock)
        let (machine, run) = try await world.run()
        try await eventually { await world.runner.agentStatus().guest != nil }
        let before = machine.guest.clockSettings.count

        for cycle in 1...2 {
            await sleep(world)
            await world.runner.hostAwoke()
            try await eventually { machine.guest.clockSettings.count == before + cycle }
        }
        // As a Virtualization.framework machine still starting: the guest ran into the sleep.
        machine.canHoldForSleep = false
        #expect(await world.runner.takeHostSleepHold() != .held)
        await world.runner.hostAwoke()
        try await eventually { machine.guest.clockSettings.count == before + 3 }
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func keepsThePersonsPauseThroughTheMacsSleep() async throws {
        let world = RunnerWorld(clock: clock)
        let (machine, run) = try await world.run()
        try await eventually { await world.runner.agentStatus().guest != nil }
        try await world.runner.pause()
        let before = machine.guest.clockSettings.count

        await sleep(world)
        await world.runner.hostAwoke()
        try await pass(.milliseconds(100))

        #expect(world.coordinator.reports.last?.pauseReason == .person)
        #expect(machine.guest.clockSettings.count == before)
        try await world.runner.resume()
        try await eventually { machine.guest.clockSettings.count == before + 1 }
        #expect(world.coordinator.reports.last?.state == .running)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func resumeEndsAHoldForTheMacsSleep() async throws {
        let world = RunnerWorld(clock: clock)
        let (machine, run) = try await world.run()
        try await eventually { await world.runner.agentStatus().guest != nil }
        let before = machine.guest.clockSettings.count
        await sleep(world)

        try await world.runner.resume()

        #expect(machine.sleepCalls == ["hold", "release"])
        #expect(world.coordinator.reports.last == .init(state: .running))
        try await eventually { machine.guest.clockSettings.count == before + 1 }
        machine.emit(.paused(Self.volumeFull))
        try await eventually { world.coordinator.reports.last?.pauseReason == Self.volumeFull }
        await #expect(throws: ServiceError.notPausedByPerson(world.spec.name, Self.volumeFull.description)) {
            try await world.runner.resume()
        }
        machine.finish(with: .stopped)
        await run.value
    }

    // Only a full wake shows the window.
    @Test func shutDownFromTheWindowEndsTheHold() async throws {
        let world = RunnerWorld(clock: clock)
        let (machine, run) = try await world.run()
        await sleep(world)

        try await world.runner.requestShutDown()

        #expect(machine.sleepCalls == ["hold", "release"])
        #expect(machine.stopRequests == 1)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func quitEndsTheHold() async throws {
        let world = RunnerWorld(clock: clock)
        let (machine, run) = try await world.run()
        try await eventually { await world.runner.agentStatus().guest != nil }
        await sleep(world)

        try await world.runner.quit(.shutDown)
        await run.value

        #expect(machine.sleepCalls == ["hold", "release"])
        #expect(machine.guest.powerOffs == 1)
        #expect(world.coordinator.reports.last == .init(state: .stopped))
    }

    // A request waits `guestAgentWait` of the guest's time; the hold is not counted. The runner's clock moves only as
    // the test moves it.
    @Test func aRequestOutlastsTheHoldWhileTheAgentIsAway() async throws {
        let wait = Duration.milliseconds(300)
        let world = RunnerWorld(clock: clock) { $0.guestAgentWait = wait }
        let (machine, run) = try await world.run { $0.isReachable = false }

        let request = Task { try await world.runner.guest(.info) }
        try await eventually { await !world.runner.agentWaiters.isEmpty }
        clock.advance(by: wait / 2)
        await sleep(world)
        clock.advance(by: wait * 10)
        // A new wait after the move: the request looked at the clock again and waits on.
        let waiting = Set(await world.runner.agentWaiters.keys)
        try await eventually { await !Set(world.runner.agentWaiters.keys).isSubset(of: waiting) }
        machine.guest.isReachable = true
        await world.runner.hostAwoke()
        clock.advance(by: VirtualMachineRunner.guestAgentRetryInterval)

        guard case .info = try await request.value else {
            Issue.record("no info")
            return
        }
        machine.finish(with: .stopped)
        await run.value
    }

    // The guest's time stands still for every hold, but a hold for room still ends the wait with its reason
    // (ADR-0073 point 2). The clock stands still too, so only the hold can end it.
    @Test func aHoldForRoomEndsAWaitForTheAgent() async throws {
        let world = RunnerWorld(clock: clock) { $0.guestAgentWait = .seconds(20) }
        let (machine, run) = try await world.run { $0.isReachable = false }
        let volumeLow = PauseReason.volumeLow(path: "/Volumes/Low/disk.img", resumesAt: 6 << 30)
        let paused = ServiceError.machinePaused(world.spec.name, volumeLow.description, reason: volumeLow)

        let request = Task { try await world.runner.guest(.info) }
        try await eventually { await !world.runner.agentWaiters.isEmpty }
        machine.emit(.paused(volumeLow))

        await #expect(throws: paused) { try await request.value }
        machine.emit(.resumed)
        machine.finish(with: .stopped)
        await run.value
    }

    // The runner's clock moves only as the test moves it, so the update's window runs out only on a hold that counts.
    @Test func theUpdateWindowStandsStillWhileHeld() async throws {
        let window = Duration.milliseconds(200)
        let world = RunnerWorld(clock: clock) { $0.agentUpdateWait = window }
        let (machine, run) = try await world.run { guest in
            guest.identity = FakeGuestAgent.identity(FakeGuestAgent.build(0x01))
            guest.updateOutcomes = [.restarts]
            guest.holdUpdates()
        }
        try await eventually { await world.runner.agentStatus().update != nil }
        clock.advance(by: window / 2)

        await sleep(world)
        clock.advance(by: window * 10)
        await world.runner.hostAwoke()
        machine.guest.releaseUpdates()

        try await eventually { world.coordinator.events.contains(.agentConnected(agent: "0.2.0 (aaaaaaaa)")) }
        #expect(!world.coordinator.events.contains { if case .agentUpdateFailed = $0 { true } else { false } })
        #expect(machine.guest.appliedPackages.count == 2)
        machine.finish(with: .stopped)
        await run.value
    }

    // MARK: - Stops

    // A stop asked while the Mac sleeps asks the guest once it is awake, and cuts no power.
    @Test(arguments: [false, true]) func vmStopWaitsForTheWake(windows: Bool) async throws {
        let world = RunnerWorld(windows: windows, clock: clock)
        let (machine, run) = try await world.run()
        try await eventually { await world.runner.agentStatus().guest != nil }
        await sleep(world)

        await world.runner.stop()
        try await pass(.seconds(1))
        #expect(machine.guest.powerOffs == 0 && machine.stops == 0)
        await world.runner.hostAwoke()
        await run.value

        #expect(machine.guest.powerOffs == 1 && machine.stops == 0)
        #expect(world.coordinator.reports.last == .init(state: .stopped))
        #expect(!world.details.contains("Turning the paused machine off."))
    }

    // The grace counts only the time the guest ran, on both stop paths; Windows' agent refuses, so the button is
    // pressed. 200 ms before the sleep and 250 after it leave the guest short of its 500. The sleep's second passes at
    // once, before the stop's loop looks again: the pause itself dates it.
    @Test(arguments: [false, true]) func aShutdownsGraceLeavesTheSleepOut(windows: Bool) async throws {
        let world = RunnerWorld(windows: windows, clock: clock)
        let (machine, run) = try await world.run()
        try await eventually { await world.runner.agentStatus().guest != nil }
        machine.guest.powerOffOutcome = windows ? .refused("Windows is busy.") : .ignored
        machine.ignoreStopRequests()

        let stop = Task { await world.runner.shutDown(timeout: .milliseconds(500)) }
        try await eventually { machine.guest.powerOffs == 1 }
        try await pass(.milliseconds(200))
        await sleep(world)
        clock.advance(by: .seconds(1))
        await world.runner.hostAwoke()
        try await pass(.milliseconds(250))
        #expect(machine.stops == 0, "the sleep did not count")
        try await drive(clock) { machine.stops == 1 }
        await stop.value
        await run.value

        #expect(
            world.coordinator.reports.last
                == .init(
                    state: .stopped,
                    detail: "The guest did not shut down within 500 milliseconds, so the machine was turned off as by "
                        + "a power cut."))
    }

    // A power/off the hold interrupts is asked again once the Mac is awake.
    @Test func windowsIsAskedAgainAfterAHoldDuringItsPowerOff() async throws {
        let world = RunnerWorld(windows: true, clock: clock) { $0.heartbeatTimeout = .seconds(10) }
        let (machine, run) = try await world.run()
        try await eventually { await world.runner.agentStatus().guest != nil }
        machine.guest.powerOffOutcome = .hangs

        await world.runner.stop()
        try await eventually { machine.guest.powerOffs == 1 }
        await sleep(world)
        try await pass(.milliseconds(300))
        #expect(machine.guest.powerOffs == 1 && machine.stops == 0)
        machine.guest.powerOffOutcome = .powersOff
        await world.runner.hostAwoke()
        await run.value

        #expect(machine.guest.powerOffs == 2 && machine.stops == 0)
        #expect(world.coordinator.reports.last == .init(state: .stopped))
    }

    // MARK: - The network after a wake

    // Connected before the sleep, without internet after it; `meanwhile` changes the Mac while it sleeps.
    func wakeWithoutInternet(
        _ world: RunnerWorld, meanwhile: () -> Void = {}
    ) async throws -> (FakeMachine, Task<Void, Never>) {
        let (machine, run) = try await world.run()
        try await eventually { world.networks() == [.connected] }
        await sleep(world)
        machine.guest.probeOutcome = .timedOut
        meanwhile()
        await world.runner.hostAwoke()
        return (machine, run)
    }

    @Test func joinsTheNetworkWhenItDidNotComeBack() async throws {
        let world = RunnerWorld(clock: clock)
        let (machine, run) = try await wakeWithoutInternet(world)

        try await drive(clock) { world.details.contains(RunnerWorld.joinedAgain) }
        #expect(machine.reconnections == [nil])
        #expect(world.details.contains { $0.hasPrefix(RunnerWorld.didNotComeBack) })
        try await pass(.milliseconds(200))
        #expect(machine.reconnections.count == 1, "once a wake")

        machine.guest.probeOutcome = .connected
        try await world.runner.pause()
        try await world.runner.resume()
        try await drive(clock) { world.networks().last == .connected }
        await sleep(world)
        machine.guest.probeOutcome = .timedOut
        await world.runner.hostAwoke()
        try await drive(clock) { machine.reconnections.count == 2 }
        try await pass(.milliseconds(200))
        #expect(machine.reconnections.count == 2)
        machine.finish(with: .stopped)
        await run.value
    }

    // The check after the wake judges a guest without an address too.
    @Test func joinsAGuestThatLostItsAddress() async throws {
        let world = RunnerWorld(clock: clock)
        let (machine, run) = try await world.run()
        try await eventually { world.networks() == [.connected] }
        await sleep(world)
        machine.guest.addresses = []
        await world.runner.hostAwoke()

        try await drive(clock) { world.details.contains(RunnerWorld.joinedAgain) }
        #expect(machine.reconnections == [nil])
        #expect(world.details.contains { $0.hasPrefix(RunnerWorld.didNotComeBack) })
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func doesNotJoinAGuestThatWasNotConnected() async throws {
        let world = RunnerWorld(clock: clock)
        let (machine, run) = try await world.run { $0.probeOutcome = .timedOut }
        try await eventually { world.networks().contains { if case .isolated = $0 { true } else { false } } }
        await sleep(world)
        await world.runner.hostAwoke()

        try await pass(.milliseconds(500))
        #expect(machine.reconnections.isEmpty)
        #expect(!world.details.contains { $0.hasPrefix(RunnerWorld.didNotComeBack) })
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func doesNotJoinAGuestThatCameBack() async throws {
        let world = RunnerWorld(clock: clock) { $0.wakeRecheck = .milliseconds(300) }
        let (machine, run) = try await wakeWithoutInternet(world)

        try await drive(clock) { world.networks().contains { if case .isolated = $0 { true } else { false } } }
        machine.guest.probeOutcome = .connected
        try await drive(clock) { world.networks().last == .connected }
        try await pass(.milliseconds(200))

        #expect(machine.reconnections.isEmpty)
        machine.finish(with: .stopped)
        await run.value
    }

    enum HostPath: CaseIterable {
        case noRoute, tunnel, neverSteady
    }

    // The Mac's own path is the guest's way out: without a steady one through a route that is not a tunnel, a join
    // would change nothing.
    @Test(arguments: HostPath.allCases) func doesNotJoinWithoutTheMacsPath(_ path: HostPath) async throws {
        let world = RunnerWorld(clock: clock) { $0.pathWait = .milliseconds(300) }
        let (machine, run) = try await wakeWithoutInternet(world) {
            switch path {
            case .noRoute: world.host.internet = nil
            case .tunnel: world.host.internet = HostRoute(interface: "utun4", isTunnel: true)
            case .neverSteady: world.path.steady = nil
            }
        }

        try await pass(.milliseconds(800))

        #expect(machine.reconnections.isEmpty)
        #expect(!world.details.contains { $0.hasPrefix(RunnerWorld.didNotComeBack) })
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func waitsForTheMacsPathToSettle() async throws {
        let world = RunnerWorld(clock: clock) { $0.pathWait = .seconds(10) }
        let (machine, run) = try await wakeWithoutInternet(world) { world.path.steady = nil }

        try await pass(.milliseconds(300))
        #expect(machine.reconnections.isEmpty)
        world.path.steady = .seconds(15)

        try await drive(clock) { machine.reconnections.count == 1 }
        machine.finish(with: .stopped)
        await run.value
    }

    // Virtualization.framework drops an attachment as the Mac's network changes; a held guest joins once it runs.
    @Test func joinsWhenTheFrameworkDropsTheAttachment() async throws {
        let world = RunnerWorld(clock: clock) { $0.lossJoinEvery = .milliseconds(100) }
        let (machine, run) = try await world.run()
        try await eventually { world.networks() == [.connected] }

        machine.emit(.networkLost("The network attachment was disconnected."))
        try await drive(clock) { machine.reconnections.count == 1 }
        try await world.runner.pause()
        machine.emit(.networkLost("The network attachment was disconnected."))
        try await pass(.milliseconds(300))
        #expect(machine.reconnections.count == 1)
        try await world.runner.resume()

        try await drive(clock) { machine.reconnections.count == 2 }
        try await drive(clock) { world.networks().last == .connected }
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func joinsAfterDroppedAttachmentsAtMostOnceAnInterval() async throws {
        let world = RunnerWorld(clock: clock) { $0.lossJoinEvery = .seconds(1) }
        let (machine, run) = try await world.run()
        try await eventually { world.networks() == [.connected] }

        let dropped = clock.now
        machine.emit(RunnerWorld.attachmentDropped)
        try await drive(clock) { machine.reconnections.count == 1 }
        try await pass(.milliseconds(100))
        machine.emit(RunnerWorld.attachmentDropped)
        try await pass(.milliseconds(300))
        #expect(machine.reconnections.count == 1, "the second waits for the interval")

        try await drive(clock) { machine.reconnections.count == 2 }
        #expect(dropped.duration(to: clock.now) >= .seconds(1))
        machine.finish(with: .stopped)
        await run.value
    }

    // One join at a time: osmatesd's restart waits for the wake's, and takes the renewed lease (ADR-0010).
    @Test func oneJoinForADaemonRestartAndAWake() async throws {
        let lease = NetworkLease(networkName: "lab")
        let renewed = NetworkLease(networkName: "lab")
        let world = RunnerWorld(spec: Fixtures.sharedNetworkSpec(), clock: clock)
        let coordinator = world.coordinator
        let (machine, run) = try await world.run(sharedNetwork: lease)
        try await eventually { world.networks() == [.connected] }
        machine.holdReconnects()
        await sleep(world)
        machine.guest.probeOutcome = .timedOut
        await world.runner.hostAwoke()
        try await drive(clock) { machine.reconnections.count == 1 }

        coordinator.replaceSharedNetwork(with: renewed)
        let rejoin = Task { await world.runner.rejoin() }
        try await pass(.milliseconds(100))
        #expect(machine.reconnections.count == 1, "the restart's join waits for the wake's")
        machine.releaseReconnects()
        await rejoin.value

        #expect(machine.reconnections == [lease, renewed])
        machine.finish(with: .stopped)
        await run.value
    }

    // A restart's join that another join served fails with it, and the rejoin tries again.
    @Test func aRestartFailsWithTheJoinThatServedIt() async throws {
        let lease = NetworkLease(networkName: "lab")
        let renewed = NetworkLease(networkName: "lab")
        let world = RunnerWorld(spec: Fixtures.sharedNetworkSpec(), clock: clock) {
            $0.lossJoinEvery = .milliseconds(10)
        }
        let coordinator = world.coordinator
        let (machine, run) = try await world.run(sharedNetwork: lease)
        try await eventually { world.networks() == [.connected] }
        machine.holdReconnects()
        await sleep(world)
        machine.guest.probeOutcome = .timedOut
        await world.runner.hostAwoke()
        try await drive(clock) { machine.reconnections.count == 1 }

        machine.emit(RunnerWorld.attachmentDropped)
        try await drive(clock) { await world.runner.networkJoinsAsked == 2 }
        coordinator.replaceSharedNetwork(with: renewed)
        let rejoin = Task { await world.runner.rejoin() }
        try await drive(clock) { await world.runner.networkJoinsAsked == 3 }
        machine.failNextReconnects(1)
        machine.releaseReconnects()
        // The join tried again waits out its retry delay on the clock.
        try await drive(clock) { machine.reconnections.count == 3 }
        await rejoin.value

        #expect(machine.reconnections == [lease, renewed, renewed], "the dropped attachment's join served the restart")
        #expect(coordinator.rejoins.map(\.sharedNetwork) == [lease, lease], "tried again from the old lease")
        machine.finish(with: .stopped)
        await run.value
    }
}
