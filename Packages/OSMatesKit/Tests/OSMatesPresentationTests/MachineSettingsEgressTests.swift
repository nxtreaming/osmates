import Foundation
import OSMatesDomain
import OSMatesPresentation
import Testing

// The Network pane's words by engine, state and path (ADR-0086 decision 6, ADR-0153 point 11).
extension MachineSettingsModelTests {
    static let kernel =
        "macOS drops its packets to 127.0.0.0/8, but services on ::1 can receive its datagrams and services on other loopback addresses its connections."
    static let allButLoopback = "It reaches this Mac’s services at every address but loopback."

    @Test func tellsWhatAnAllowlistCostsBeforeItIsChosen() async throws {
        let machine = try await machine()
        let stopped = try await model(machine)
        #expect(
            stopped.egressFooter == [
                "With Allowed Destinations Only, every packet of dev goes through OSMates. \(stopped.relayCost)",
                "When it starts: \(Self.kernel)",
            ])
        #expect(!stopped.asksBeforeLimiting(to: .allowlist) && !stopped.offersRestart)

        try await run(machine)
        let running = try await model(machine)
        #expect(running.asksBeforeLimiting(to: .allowlist), "the direct run's network goes off for it")
        #expect(!running.asksBeforeLimiting(to: .blocked))
        #expect(running.egressFooter.count == 2 && running.egressFooter.first?.hasPrefix("With Allowed") == true)
        #expect(running.egressFooter.last == Self.kernel)
        #expect(!running.offersRestart)
    }

    @Test func saysAStoppedMachineTakesItsPolicyAtItsStart() async throws {
        var machine = try await machine()
        machine.egress = EgressPolicy(mode: .allowlist, rules: [try EgressRule("example.com")])
        try await store.update(machine)
        let stopped = try await model(machine)
        #expect(
            stopped.egressFooter == [
                "Takes effect when dev starts.",
                "Every packet of dev goes through OSMates. \(stopped.relayCost)",
                "When it starts: It reaches none of this Mac’s services.",
            ])
    }

    @Test func offersARestartForFullSpeedOrAWaitingAllowlist() async throws {
        let machine = try await machine()
        try await run(machine)
        control.egressRun = EgressStatus(policy: .open, path: .filtered, run: .filtered, pathFollowsPolicy: true)
        let slow = try await model(machine)
        #expect(slow.egressFooter.first == "dev gets its full speed back when it restarts.")
        #expect(slow.offersRestart && !slow.asksBeforeLimiting(to: .allowlist))

        control.egressRun = EgressStatus(
            policy: EgressPolicy(mode: .allowlist), path: .direct, run: .detached, restartNeeded: true,
            pathFollowsPolicy: true)
        let waiting = try await model(machine)
        #expect(waiting.egressFooter.first == "dev’s network is off until OSMates restarts it.")
        #expect(waiting.offersRestart)
    }

    // An engine run is filtered on every policy: no cost line, no restart for speed, no question.
    @Test func saysNothingOfTheRelayOnTheEngine() async throws {
        let machine = try await windows(display: DisplaySpec(width: 2560, height: 1600, scale: 2))
        #expect(try await model(machine).egressFooter == ["When it starts: \(Self.allButLoopback)"])
        try await run(machine)
        control.egressRun = EgressStatus(policy: .open, path: .filtered, run: .filtered)
        let running = try await model(machine)
        #expect(running.egressFooter == [Self.allButLoopback])
        #expect(!running.offersRestart && !running.asksBeforeLimiting(to: .allowlist))
    }

    @Test func theFooterFollowsTheRunNotThePolicy() async throws {
        let machine = try await machine()
        #expect(try await model(machine).egressFooter.last == "When it starts: \(Self.kernel)")
        try await run(machine)
        control.egressRun = EgressStatus(policy: .open, path: .filtered, run: .filtered, pathFollowsPolicy: true)
        let setOpen = try await model(machine).egressFooter
        #expect(setOpen.suffix(2) == [Self.allButLoopback, "After a restart: \(Self.kernel)"])
        control.egressRun = EgressStatus(policy: .open, path: .direct, run: .direct, pathFollowsPolicy: true)
        #expect(try await model(machine).egressFooter.last == Self.kernel)
        #expect(try await !model(machine).egressFooter.contains { $0.hasPrefix("After a restart") })
        control.egressRun = EgressStatus(policy: .blocked, path: .direct, run: .detached, pathFollowsPolicy: true)
        #expect(try await model(machine).egressFooter.last == "It reaches none of this Mac’s services.")
    }
}
