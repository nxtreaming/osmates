import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// Restarts 3 minutes into the agent's silence, 3 times an hour; held time and the Mac's sleep do not count (ADR-0158).
@Suite(.timeLimit(.minutes(1))) struct MachineWatchdogTests {
    let target = FakeWatchdogTarget()
    let audit = FakeAuditRecorder()
    let clock = ManualClock()
    let date = Locked(Date(timeIntervalSince1970: 2_000_000_000))
    let store = FakeWatchdogRestartStore()

    func makeWatchdog(store: FakeWatchdogRestartStore? = nil) -> (MachineWatchdog, Task<Void, Never>) {
        var timing = MachineWatchdog.Timing()
        timing.clock = clock
        let date = date
        let watchdog = MachineWatchdog(
            target: target, audit: audit, store: store ?? self.store, timing: timing, now: { date.value })
        return (watchdog, Task { await watchdog.run() })
    }

    func machine(_ name: String = "dev", watchdog: Bool? = true, ephemeral: Bool = false) -> MachineConfiguration {
        var machine = MachineConfiguration(
            name: name, cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30,
            network: .nat(macAddress: MACAddress.randomLocallyAdministered()), account: GuestAccount(user: "me"),
            isEphemeral: ephemeral)
        machine.watchdog = watchdog
        target.set(machine)
        return machine
    }

    func note(_ watchdog: MachineWatchdog, _ kind: VirtualMachineEvent.Kind, _ machine: MachineConfiguration) {
        watchdog.note(VirtualMachineEvent(sequence: 0, machine: machine.id, name: machine.name, kind: kind))
    }

    // Events are taken in order: once a watched marker's loss counts, every event before it was taken.
    func settle(_ watchdog: MachineWatchdog, counting: Int) async throws {
        let marker = machine("marker-\(UUID().uuidString.prefix(6))")
        note(watchdog, .agentLost, marker)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { clock.sleepers == counting + 1 }
        note(watchdog, .deleted, marker)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { clock.sleepers == counting }
    }

    func restartsAnnounced(_ machine: MachineConfiguration) -> [Int] {
        target.announced(of: machine.id).compactMap {
            if case .watchdogRestarting(let count) = $0 { count } else { nil }
        }
    }

    func leftStopped(_ machine: MachineConfiguration) -> [Explanation] {
        target.announced(of: machine.id).compactMap {
            if case .watchdogLeftStopped(let explanation) = $0 { explanation } else { nil }
        }
    }

    func refusals(_ machine: MachineConfiguration) -> [Explanation] {
        target.announced(of: machine.id).compactMap {
            if case .watchdogRefused(let explanation) = $0 { explanation } else { nil }
        }
    }

    // One loss that ends in a restart, then the new run's first state.
    func hangs(_ watchdog: MachineWatchdog, _ machine: MachineConfiguration) async throws {
        let restarts = target.actions.count
        let announced = restartsAnnounced(machine).count
        note(watchdog, .agentLost, machine)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { clock.sleepers == 1 }
        clock.advance(by: Watchdog.afterLoss)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { target.actions.count == restarts + 1 }
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) {
            restartsAnnounced(machine).count == announced + 1
        }
        note(watchdog, .state(.stopping, detail: nil), machine)
        try await settle(watchdog, counting: 0)
    }

    @Test func restartsThreeMinutesIntoTheSilence() async throws {
        let dev = machine()
        let (watchdog, running) = makeWatchdog()
        defer { running.cancel() }

        note(watchdog, .agentLost, dev)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { clock.sleepers == 1 }
        clock.advance(by: Watchdog.afterLoss - .seconds(1))
        #expect(target.actions.isEmpty, "not 10 seconds short of 3 minutes")
        clock.advance(by: .seconds(1))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { target.actions == [.restart(dev.id)] }

        #expect(Watchdog.afterLoss + .seconds(10) == Watchdog.silence)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { restartsAnnounced(dev) == [1] }
        #expect(store.restarts[dev.id]?.dates == [date.value])
        #expect(leftStopped(dev).isEmpty)
        let call = try #require(audit.calls.first)
        #expect(call.call.op == "restartMachine")
        #expect(call.by == AuditActor(kind: .osmatesd, session: "watchdog"))
        #expect(call.call.machine == AuditMachine(id: dev.id, name: dev.name))
        #expect(call.call.detail["restartsInHour"] == 1 && call.call.detail["silence"] == 180)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { audit.results == [.ok] }
    }

    @Test func noRestartWhileTheMacSleeps() async throws {
        let dev = machine()
        let (watchdog, running) = makeWatchdog()
        defer { running.cancel() }

        note(watchdog, .agentLost, dev)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { clock.sleepers == 1 }
        clock.advance(by: .seconds(100))
        // The Mac's sleep holds the machine through its dark wakes, and the suspending clock stands still between them.
        note(watchdog, .state(.paused, detail: PauseReason.hostAsleep.description), dev)
        target.set(.paused, of: dev.id)
        target.hold(dev.id, for: .seconds(600))
        clock.advance(by: .seconds(600))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { clock.sleepers == 1 }
        #expect(target.actions.isEmpty)
        note(watchdog, .state(.running, detail: nil), dev)
        target.set(.running, of: dev.id)
        clock.advance(by: .seconds(69))
        #expect(target.actions.isEmpty, "the 100 seconds before the sleep count, the sleep does not")
        clock.advance(by: .seconds(1))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { target.actions == [.restart(dev.id)] }
    }

    @Test func aSnapshotsHoldDoesNotCount() async throws {
        let dev = machine()
        let (watchdog, running) = makeWatchdog()
        defer { running.cancel() }

        note(watchdog, .agentLost, dev)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { clock.sleepers == 1 }
        target.hold(dev.id, for: .seconds(60))
        clock.advance(by: Watchdog.afterLoss)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { clock.sleepers == 1 }
        #expect(target.actions.isEmpty)
        clock.advance(by: .seconds(60))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { target.actions == [.restart(dev.id)] }
    }

    @Test func theFourthTimeInAnHourStopsItAndLeavesItStopped() async throws {
        let dev = machine()
        let (watchdog, running) = makeWatchdog()
        defer { running.cancel() }

        for _ in 1...3 {
            try await hangs(watchdog, dev)
            date.withLock { $0 += 10 * 60 }
        }
        #expect(target.actions == Array(repeating: .restart(dev.id), count: 3))
        #expect(restartsAnnounced(dev) == [1, 2, 3])

        note(watchdog, .agentLost, dev)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { clock.sleepers == 1 }
        clock.advance(by: Watchdog.afterLoss)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { leftStopped(dev).count == 1 }

        #expect(target.actions.last == .stop(dev.id))
        #expect(restartsAnnounced(dev) == [1, 2, 3], "no restart the fourth time")
        #expect(await target.state(of: dev.id) == .stopped)
        #expect(leftStopped(dev) == [Watchdog.leftStopped(name: "dev")])
        #expect(leftStopped(dev).first?.actions == [.start(machine: "dev", withoutNetwork: false, queue: false)])
        let stop = try #require(audit.calls.last)
        #expect(stop.call.op == "stop" && stop.by == MachineWatchdog.actor)
        #expect(stop.call.detail["restartsInHour"] == 3)
        #expect(audit.calls.allSatisfy { $0.by.kind == .osmatesd && $0.by.session == "watchdog" })

        // An hour after the first restart, a restart is due again.
        target.set(.running, of: dev.id)
        note(watchdog, .state(.starting, detail: nil), dev)
        date.withLock { $0 += 31 * 60 }
        note(watchdog, .agentLost, dev)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { clock.sleepers == 1 }
        clock.advance(by: Watchdog.afterLoss)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { restartsAnnounced(dev) == [1, 2, 3, 3] }
        #expect(target.actions.last == .restart(dev.id))
    }

    @Test func aFourthTimeWhoseStopFailsCountsAgain() async throws {
        let dev = machine()
        let (watchdog, running) = makeWatchdog()
        defer { running.cancel() }
        for _ in 1...3 {
            try await hangs(watchdog, dev)
        }
        target.failStops(.controlFailed("dev did not turn off."))

        note(watchdog, .agentLost, dev)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { clock.sleepers == 1 }
        clock.advance(by: Watchdog.afterLoss)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) {
            target.actions.last == .stop(dev.id) && clock.sleepers == 1
        }

        #expect(leftStopped(dev).isEmpty)
        #expect(audit.results.last?.result == .failed)
        #expect(refusals(dev) == [Explanation(ServiceError.controlFailed("dev did not turn off."))])
        target.failStops(nil)
        clock.advance(by: Watchdog.afterLoss)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { leftStopped(dev).count == 1 }
    }

    @Test func isOffByDefault() async throws {
        let off = machine("off", watchdog: nil)
        let turnedOff = machine("turned-off", watchdog: false)
        let temporary = machine("temporary", ephemeral: true)
        let (watchdog, running) = makeWatchdog()
        defer { running.cancel() }

        for machine in [off, turnedOff, temporary] {
            note(watchdog, .agentLost, machine)
        }
        try await settle(watchdog, counting: 0)
        clock.advance(by: Watchdog.silence * 10)
        try await settle(watchdog, counting: 0)

        #expect(target.actions.isEmpty)
        for machine in [off, turnedOff, temporary] {
            #expect(target.announced(of: machine.id).isEmpty)
        }
    }

    @Test(arguments: [
        VirtualMachineEvent.Kind.agentConnected(agent: "1.0"), .restarted(inARow: nil),
        .resumedFromMemory(RestoredMemory(savedAt: .now)), .state(.stopping, detail: nil),
        .state(.failed, detail: "panic"), .deleted,
    ])
    func anAnswerOrANewRunEndsTheSilence(_ kind: VirtualMachineEvent.Kind) async throws {
        let dev = machine()
        let (watchdog, running) = makeWatchdog()
        defer { running.cancel() }

        note(watchdog, .agentLost, dev)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { clock.sleepers == 1 }
        clock.advance(by: .seconds(100))
        note(watchdog, kind, dev)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { clock.sleepers == 0 }
        clock.advance(by: Watchdog.silence)
        try await settle(watchdog, counting: 0)

        #expect(target.actions.isEmpty)
    }

    @Test func turnedOnWhileSilentItCountsFromThen() async throws {
        var dev = machine(watchdog: nil)
        let (watchdog, running) = makeWatchdog()
        defer { running.cancel() }

        note(watchdog, .agentLost, dev)
        try await settle(watchdog, counting: 0)
        clock.advance(by: Watchdog.silence)
        #expect(target.actions.isEmpty)
        dev.watchdog = true
        target.set(dev)
        note(watchdog, .settingsChanged, dev)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { clock.sleepers == 1 }
        clock.advance(by: Watchdog.afterLoss)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { target.actions.last == .restart(dev.id) }

        // Turned off, it stops counting.
        note(watchdog, .state(.stopping, detail: nil), dev)
        note(watchdog, .agentLost, dev)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { clock.sleepers == 1 }
        dev.watchdog = nil
        target.set(dev)
        note(watchdog, .settingsChanged, dev)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { clock.sleepers == 0 }
    }

    // A refused restart is no restart: the event says why once a silence, and the audit has each call.
    @Test func aRestartRefusedBeforeItsStopIsNoneAndTheSilenceCountsAgain() async throws {
        let dev = machine()
        let (watchdog, running) = makeWatchdog()
        defer { running.cancel() }
        let update = ServiceError.updatePending("OSMates is updating.")
        target.nextRestart(.refused(update))

        note(watchdog, .agentLost, dev)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { clock.sleepers == 1 }
        for attempt in 1...2 {
            clock.advance(by: Watchdog.afterLoss)
            try await eventually(timeout: .seconds(10), every: .milliseconds(5)) {
                target.actions.count == attempt && clock.sleepers == 1
            }
        }
        #expect(leftStopped(dev).isEmpty)
        #expect(restartsAnnounced(dev).isEmpty, "nothing restarted")
        #expect(refusals(dev) == [Explanation(update)])
        #expect(audit.results.map(\.result) == [.failed, .failed])
        #expect(store.restarts[dev.id]?.dates ?? [] == [])

        target.nextRestart(.runs)
        clock.advance(by: Watchdog.afterLoss)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { target.actions.count == 3 }
        #expect(restartsAnnounced(dev) == [1], "the refused ones were no restarts")
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { audit.results.count == 3 }
        #expect(audit.results.last?.result == .ok)
        #expect(refusals(dev).count == 1)
    }

    @Test func aRefusalOfANewSilenceIsToldAgain() async throws {
        let dev = machine()
        let (watchdog, running) = makeWatchdog()
        defer { running.cancel() }
        target.nextRestart(.refused(.updatePending("OSMates is updating.")))

        note(watchdog, .agentLost, dev)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { clock.sleepers == 1 }
        clock.advance(by: Watchdog.afterLoss)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) {
            refusals(dev).count == 1 && clock.sleepers == 1
        }
        note(watchdog, .agentConnected(agent: "1.0"), dev)
        note(watchdog, .agentLost, dev)
        try await settle(watchdog, counting: 1)
        clock.advance(by: Watchdog.afterLoss)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { refusals(dev).count == 2 }
    }

    // osmatesd's relaunch keeps the hour's restarts, and the hour's end drops them (ADR-0158 point 6).
    @Test func keepsTheHoursRestartsAcrossARelaunch() async throws {
        let dev = machine()
        let old = machine("old")
        let gone = machine("gone")
        let now = date.value
        let earlier = FakeWatchdogRestartStore([
            dev.id: WatchdogRestarts(dates: [-50.0, -40, -30].map { now.addingTimeInterval($0 * 60) }),
            old.id: WatchdogRestarts(dates: [now.addingTimeInterval(-61 * 60)]),
            gone.id: WatchdogRestarts(dates: [now.addingTimeInterval(-5 * 60)]),
        ])
        let (watchdog, running) = makeWatchdog(store: earlier)
        defer { running.cancel() }

        note(watchdog, .agentLost, dev)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { clock.sleepers == 1 }
        clock.advance(by: Watchdog.afterLoss)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { leftStopped(dev).count == 1 }
        #expect(target.actions == [.stop(dev.id)], "a fourth time within the hour")

        note(watchdog, .deleted, gone)
        note(watchdog, .agentLost, old)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { clock.sleepers == 1 }
        clock.advance(by: Watchdog.afterLoss)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { target.actions.last == .restart(old.id) }
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { restartsAnnounced(old) == [1] }
        #expect(earlier.restarts[old.id]?.dates == [now])
        #expect(earlier.restarts[gone.id] == nil)
        #expect(earlier.restarts[dev.id]?.dates.count == 3)
    }

    @Test func aRestartWhoseStartFailsLeavesItStoppedAndSaysWhy() async throws {
        let dev = machine()
        let (watchdog, running) = makeWatchdog()
        defer { running.cancel() }
        target.nextRestart(.startFails(.launchFailed("the worker did not launch")))

        note(watchdog, .agentLost, dev)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { clock.sleepers == 1 }
        clock.advance(by: Watchdog.afterLoss)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { leftStopped(dev).count == 1 }

        let explanation = try #require(leftStopped(dev).first)
        #expect(explanation.description.hasPrefix("dev's guest agent didn't answer for 3 minutes, so OSMates shut it"))
        #expect(explanation.description.contains("the worker did not launch"))
        #expect(!explanation.actions.isEmpty)
        #expect(audit.results.first?.result == .failed)
    }

    @Test func aRestartWhoseNewRunFailsLeavesItStoppedAndSaysWhy() async throws {
        let dev = machine()
        let (watchdog, running) = makeWatchdog()
        defer { running.cancel() }

        note(watchdog, .agentLost, dev)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { clock.sleepers == 1 }
        clock.advance(by: Watchdog.afterLoss)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { target.actions == [.restart(dev.id)] }
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { restartsAnnounced(dev) == [1] }
        // The old run's stop is no failure; the new run's is.
        for state in [VirtualMachineState.stopping, .stopped, .starting] {
            note(watchdog, .state(state, detail: nil), dev)
        }
        note(watchdog, .state(.failed, detail: "The guest's kernel panicked."), dev)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { leftStopped(dev).count == 1 }

        let explanation = try #require(leftStopped(dev).first)
        #expect(explanation.description.contains("and it didn't start: The guest's kernel panicked."))
        #expect(explanation.actions == [.start(machine: "dev", withoutNetwork: false, queue: false)])

        // Once a new run runs, its later end is no restart's.
        note(watchdog, .agentLost, dev)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { clock.sleepers == 1 }
        clock.advance(by: Watchdog.afterLoss)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { target.actions.count == 2 }
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { restartsAnnounced(dev) == [1, 2] }
        for state in [VirtualMachineState.stopping, .stopped, .starting, .running] {
            note(watchdog, .state(state, detail: nil), dev)
        }
        note(watchdog, .state(.failed, detail: "The guest's kernel panicked."), dev)
        try await settle(watchdog, counting: 0)
        #expect(leftStopped(dev).count == 1)
    }

    @Test func aRestartAnotherRequestTookIsNoFailure() async throws {
        let dev = machine()
        let (watchdog, running) = makeWatchdog()
        defer { running.cancel() }
        target.nextRestart(.givesWay)

        note(watchdog, .agentLost, dev)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { clock.sleepers == 1 }
        clock.advance(by: Watchdog.afterLoss)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { audit.results.count == 1 }

        #expect(audit.results == [AuditOutcome(.cancelled)])
        #expect(leftStopped(dev).isEmpty)
    }
}
