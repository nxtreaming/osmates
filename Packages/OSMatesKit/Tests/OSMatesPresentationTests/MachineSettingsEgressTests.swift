import Foundation
import OSMatesDomain
import OSMatesPresentation
import Testing

// The Network pane's words by engine, state and path: when a change applies, and on Virtualization.framework what
// Allowed Destinations Only costs before it is chosen (ADR-0086 decision 6).
extension MachineSettingsModelTests {
    @Test func tellsWhatAnAllowlistCostsBeforeItIsChosen() async throws {
        let machine = try await machine()
        let stopped = try await model(machine)
        #expect(
            stopped.egressFooter == [
                "With Allowed Destinations Only, every packet of dev goes through OSMates. \(stopped.relayCost)"
            ])
        #expect(!stopped.asksBeforeLimiting(to: .allowlist) && !stopped.offersRestart)

        try await run(machine)
        let running = try await model(machine)
        #expect(running.asksBeforeLimiting(to: .allowlist), "the direct run's network goes off for it")
        #expect(!running.asksBeforeLimiting(to: .blocked))
        #expect(running.egressFooter.count == 1 && running.egressFooter.last?.hasPrefix("With Allowed") == true)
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
        #expect(try await model(machine).egressFooter.isEmpty)
        try await run(machine)
        control.egressRun = EgressStatus(policy: .open, path: .filtered, run: .filtered)
        let running = try await model(machine)
        #expect(running.egressFooter.isEmpty)
        #expect(!running.offersRestart && !running.asksBeforeLimiting(to: .allowlist))
    }
}
