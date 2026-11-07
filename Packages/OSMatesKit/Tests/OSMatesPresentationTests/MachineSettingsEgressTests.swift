import Foundation
import OSMatesDomain
import OSMatesPresentation
import Testing

// The Network pane's notes by engine, state and path (ADR-0086 decision 6, ADR-0153 point 11).
extension MachineSettingsModelTests {
    @Test func tellsWhatAnAllowlistCostsBeforeItIsChosen() async throws {
        let machine = try await machine()
        let stopped = try await model(machine)
        #expect(stopped.egressNotes == [.relayed(now: false), .reachesAtStart(.kernel)])
        #expect(stopped.relaysWhenLimited)
        #expect(!stopped.asksBeforeLimiting(to: .allowlist) && !stopped.offersRestart)

        try await run(machine)
        let running = try await model(machine)
        #expect(running.asksBeforeLimiting(to: .allowlist), "the direct run's network goes off for it")
        #expect(!running.asksBeforeLimiting(to: .blocked))
        #expect(running.egressNotes == [.relayed(now: false), .reaches(.kernel)])
        #expect(!running.offersRestart)
    }

    @Test func saysAStoppedMachineTakesItsPolicyAtItsStart() async throws {
        var machine = try await machine()
        machine.egress = EgressPolicy(mode: .allowlist, rules: [try EgressRule("example.com")])
        try await store.update(machine)
        let stopped = try await model(machine)
        #expect(stopped.egressNotes == [.appliesAtStart, .relayed(now: true), .reachesAtStart(.none)])
    }

    @Test func offersARestartForFullSpeedOrAWaitingAllowlist() async throws {
        let machine = try await machine()
        try await run(machine)
        control.egressRun = EgressStatus(policy: .open, path: .filtered, run: .filtered, pathFollowsPolicy: true)
        let slow = try await model(machine)
        #expect(slow.egressNotes.first == .fullSpeedAfterRestart)
        #expect(slow.offersRestart && !slow.asksBeforeLimiting(to: .allowlist))

        control.egressRun = EgressStatus(
            policy: EgressPolicy(mode: .allowlist), path: .direct, run: .detached, restartNeeded: true,
            pathFollowsPolicy: true)
        let waiting = try await model(machine)
        #expect(waiting.egressNotes.first == .offUntilRestart)
        #expect(waiting.offersRestart)
    }

    // An engine run is filtered on every policy: no relay note, no restart for speed, no question.
    @Test func saysNothingOfTheRelayOnTheEngine() async throws {
        let machine = try await windows(display: DisplaySpec(width: 2560, height: 1600, scale: 2))
        let stopped = try await model(machine)
        #expect(stopped.egressNotes == [.reachesAtStart(.allButLoopback)] && !stopped.relaysWhenLimited)
        try await run(machine)
        control.egressRun = EgressStatus(policy: .open, path: .filtered, run: .filtered)
        let running = try await model(machine)
        #expect(running.egressNotes == [.reaches(.allButLoopback)])
        #expect(!running.offersRestart && !running.asksBeforeLimiting(to: .allowlist))
    }

    @Test func theNotesFollowTheRunNotThePolicy() async throws {
        let machine = try await machine()
        #expect(try await model(machine).egressNotes.last == .reachesAtStart(.kernel))
        try await run(machine)
        control.egressRun = EgressStatus(policy: .open, path: .filtered, run: .filtered, pathFollowsPolicy: true)
        let setOpen = try await model(machine).egressNotes
        #expect(setOpen.suffix(2) == [.reaches(.allButLoopback), .reachesAfterRestart(.kernel)])
        control.egressRun = EgressStatus(policy: .open, path: .direct, run: .direct, pathFollowsPolicy: true)
        let direct = try await model(machine).egressNotes
        #expect(direct.last == .reaches(.kernel))
        #expect(!direct.contains { if case .reachesAfterRestart = $0 { true } else { false } })
        control.egressRun = EgressStatus(policy: .blocked, path: .direct, run: .detached, pathFollowsPolicy: true)
        #expect(try await model(machine).egressNotes.last == .reaches(.none))
    }
}
