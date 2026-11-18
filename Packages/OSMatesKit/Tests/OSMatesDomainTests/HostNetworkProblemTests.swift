import Foundation
import OSMatesDomain
import Testing

@Suite struct HostNetworkProblemTests {
    @Test func wordsEachStepAndCause() {
        let hung = HostNetworkProblem(step: .createNetwork, cause: .noAnswer(afterMilliseconds: 8000))
        #expect(
            hung.description.hasPrefix(
                "The network could not start: macOS's network sharing service did not answer within 8 seconds while "
                    + "making the machine's network."))
        #expect(hung.isUnanswered)
        let pending = HostNetworkProblem(step: .startInterface, cause: .pending(waitedMilliseconds: 61_500))
        #expect(
            pending.description.hasPrefix(
                "The network could not start: macOS's network sharing service has not answered an earlier request "
                    + "for 61.5 seconds, so starting the machine's network interface was not tried."))
        let machine = HostNetworkProblem(step: .startMachine, cause: .noAnswer(afterMilliseconds: 15_000))
        #expect(machine.description.contains("did not finish starting within 15 seconds"))
        let busy = HostNetworkProblem(
            step: .startInterface, cause: .refused(status: 1009, meaning: "the network sharing service is busy"))
        #expect(!busy.isUnanswered)
        #expect(busy.description.contains("vmnet refused starting the machine's network interface"))
        #expect(busy.description.contains("System Settings > General > Sharing"))
        for step in [HostNetworkProblem.Step.sharedNetwork, .rebuildNetwork] {
            #expect(!HostNetworkProblem(step: step, cause: .noAnswer(afterMilliseconds: 8000)).description.isEmpty)
        }
    }

    // On macOS 27.0 the service stops answering unless the firewall is on with stealth mode on, which its Options set
    // once it is on; the text says how to get there.
    @Test func addsTheFirewallAndTheRouteAndWhatToDo() {
        var problem = HostNetworkProblem(
            step: .createNetwork, cause: .noAnswer(afterMilliseconds: 8000),
            firewall: ["Firewall is disabled. (State = 0)", "Firewall stealth mode is off"],
            internet: .through(HostRoute(interface: "en1", isTunnel: false)))
        #expect(problem.isFirewallOn == false && problem.isStealthModeOn == false)
        #expect(
            problem.description.contains(
                "The Mac's firewall: Firewall is disabled. (State = 0); Firewall stealth mode is off."))
        #expect(problem.description.contains("The Mac reaches the internet through en1."))
        #expect(
            problem.description.contains(
                "On macOS 27.0, the network sharing service stops answering unless the firewall's stealth mode is "
                    + "on. Until the Mac restarts, run sudo pfctl -E in Terminal"))
        #expect(
            problem.description.contains(
                "turn the firewall on in System Settings > Network > Firewall, turn on Enable stealth mode in its "
                    + "Options, then restart the Mac."))
        problem.firewall = ["Firewall is enabled. (State = 1)", "Firewall stealth mode is on"]
        problem.internet = .through(HostRoute(interface: "utun4", isTunnel: true))
        #expect(problem.isFirewallOn == true && problem.isStealthModeOn == true)
        #expect(problem.description.contains("through utun4, a tunnel such as a VPN."))
        #expect(problem.description.hasSuffix("Restart the Mac and start the machine again."))
        problem.firewall = []
        problem.internet = .noRoute
        #expect(problem.isFirewallOn == nil && problem.isStealthModeOn == nil)
        #expect(problem.description.contains("The Mac has no route to the internet."))
        #expect(
            problem.description.contains(
                "If the firewall or its stealth mode is off, the network sharing service of macOS 27.0 stops "
                    + "answering."))
        #expect(problem.description.hasSuffix("Otherwise, restart the Mac and start the machine again."))
    }

    // socketfilterfw sets the two apart: stealth mode can stay on with the firewall off, which keeps nothing answering.
    @Test func stealthModeCountsOnlyWithTheFirewallOn() {
        var problem = HostNetworkProblem(
            step: .createNetwork, cause: .noAnswer(afterMilliseconds: 8000),
            firewall: ["Firewall is disabled. (State = 0)", "Firewall stealth mode is on"])
        #expect(problem.description.contains("turn the firewall on in System Settings > Network > Firewall"))
        problem.firewall = ["Firewall is enabled. (State = 1)", "Firewall stealth mode is off"]
        #expect(
            problem.description.contains(
                "turn on Enable stealth mode in System Settings > Network > Firewall > Options, then restart the Mac."))
        #expect(!problem.description.contains("turn the firewall on"))
        problem.firewall = ["Firewall stealth mode is on"]
        #expect(problem.description.contains("If the firewall or its stealth mode is off"))
    }

    // pfctl -E holds pf until the Mac restarts, so only a cause that may be pf's names it.
    @Test func namesTheCommandThatHoldsUntilARestartWhereStealthModeMayBeOff() {
        let command =
            "Until the Mac restarts, run sudo pfctl -E in Terminal, which loads no filter rules, then start the "
            + "machine again. To fix it for good,"
        let firewalls: [[String]] = [
            [], ["Firewall is disabled. (State = 0)", "Firewall stealth mode is off"],
            ["Firewall is disabled. (State = 0)", "Firewall stealth mode is on"],
            ["Firewall is enabled. (State = 1)", "Firewall stealth mode is off"],
        ]
        for firewall in firewalls {
            for cause in [
                HostNetworkProblem.Cause.noAnswer(afterMilliseconds: 8000), .pending(waitedMilliseconds: 9000),
                .disconnected("The attachment failed."),
            ] {
                let problem = HostNetworkProblem(step: .createNetwork, cause: cause, firewall: firewall)
                let suggestion = problem.explanation(machine: "dev").suggestion
                #expect(suggestion?.contains(command) == true, "\(firewall) \(cause)")
            }
        }
        let quiet: [HostNetworkProblem] = [
            HostNetworkProblem(
                step: .createNetwork, cause: .noAnswer(afterMilliseconds: 8000),
                firewall: ["Firewall is enabled. (State = 1)", "Firewall stealth mode is on"]),
            Self.refused(1009), Self.refused(1001),
            HostNetworkProblem(step: .startInterface, cause: .socket(code: 55, meaning: "No buffer space available")),
        ]
        for problem in quiet {
            #expect(problem.explanation(machine: "dev").suggestion?.contains("pfctl") == false, "\(problem.cause)")
        }
    }

    // ADR-0104: the suggestion follows the cause, never says to start without a network, which is the action, nor to
    // update; macOS's change since a machine last had its network joins the problem.
    @Test func suggestsByCauseAndOffersTheStartWithoutNetworkAsItsAction() {
        let unanswered = HostNetworkProblem(step: .createNetwork, cause: .noAnswer(afterMilliseconds: 8000))
        let cases: [(HostNetworkProblem, String)] = [
            (unanswered, "If the firewall or its stealth mode is off, the network sharing service"),
            (
                HostNetworkProblem(
                    step: .createNetwork, cause: .noAnswer(afterMilliseconds: 8000),
                    firewall: ["Firewall is disabled. (State = 0)", "Firewall stealth mode is off"]),
                "turn the firewall on in System Settings > Network > Firewall"
            ),
            (
                HostNetworkProblem(
                    step: .createNetwork, cause: .noAnswer(afterMilliseconds: 8000),
                    firewall: ["Firewall is enabled. (State = 1)", "Firewall stealth mode is off"]),
                "turn on Enable stealth mode"
            ),
            (
                HostNetworkProblem(
                    step: .createNetwork, cause: .pending(waitedMilliseconds: 9000),
                    firewall: ["Firewall is enabled. (State = 1)", "Firewall stealth mode is on"]),
                "Restart the Mac and start the machine again."
            ),
            (Self.refused(1009), "Turn off Internet Sharing in System Settings > General > Sharing"),
            (Self.refused(1010), "vmnet says OSMates is missing authorization. Restart the Mac"),
            (Self.refused(1005), "vmnet denied OSMates permission. Restart the Mac"),
            (Self.refused(1002), "Quit apps to free memory"),
            (Self.refused(1001), "Start the machine again."),
            (
                HostNetworkProblem(
                    step: .startMachine, cause: .disconnected("The attachment failed (VZErrorDomain 7)")),
                "If the firewall or its stealth mode is off"
            ),
        ]
        for (problem, suggestion) in cases {
            let explanation = problem.explanation(machine: "dev")
            #expect(explanation.problem.description.hasPrefix("The network could not start:"))
            #expect(explanation.suggestion?.contains(suggestion) == true, "\(problem.cause)")
            #expect(explanation.suggestion?.localizedCaseInsensitiveContains("without a network") == false)
            #expect(explanation.suggestion?.localizedCaseInsensitiveContains("update") == false)
            #expect(explanation.actions == [.start(machine: "dev", withoutNetwork: true, queue: false)])
            #expect(problem.explanation(machine: nil).actions.isEmpty)
        }
        let disconnected = HostNetworkProblem(step: .startMachine, cause: .disconnected("The attachment failed."))
        #expect(
            disconnected.description.contains(
                "disconnected the machine's network as it started: The attachment failed."))
        #expect(!disconnected.isUnanswered)
    }

    // A socket of the worker's own is not vmnet's refusal: it names the socket pair and errno (ADR-0086).
    @Test func namesAFailedSocketPairAsTheWorkersOwn() {
        let problem = HostNetworkProblem(
            step: .startInterface, cause: .socket(code: 55, meaning: "No buffer space available"))
        let explanation = problem.explanation(machine: "dev")
        #expect(
            explanation.problem.description
                == "The network could not start: macOS refused the socket pair that carries the machine's frames to "
                + "OSMates: No buffer space available (errno 55).")
        #expect(!explanation.problem.description.contains("vmnet"))
        #expect(explanation.suggestion == "Quit apps to free memory, then start the machine again.")
        #expect(!problem.isUnanswered)
    }

    @Test func namesTheChangeOfMacOSSinceAMachineLastHadItsNetwork() {
        var problem = HostNetworkProblem(step: .createNetwork, cause: .noAnswer(afterMilliseconds: 8000))
        #expect(!problem.description.contains("macOS changed"))
        problem.systemChange = HostSystemChange(
            from: HostSystem(version: "27.0", build: "26A428"), to: HostSystem(version: "27.0.1", build: "26A434"))
        #expect(
            problem.explanation(machine: nil).problem.description.contains(
                "macOS changed from 27.0 (26A428) to 27.0.1 (26A434) since a machine last had its network."))
        #expect(HostSystemChange.between(nil, HostSystem(version: "27.0", build: "26A428")) == nil)
        let same = HostSystem(version: "27.0", build: "26A428")
        #expect(HostSystemChange.between(same, same) == nil)
    }

    static func refused(_ status: UInt32) -> HostNetworkProblem {
        HostNetworkProblem(step: .startInterface, cause: .refused(status: status, meaning: "vmnet's words"))
    }

    @Test func roundTripsThroughJSON() throws {
        let problem = HostNetworkProblem(
            step: .startMachine, cause: .refused(status: 1001, meaning: "general failure"), firewall: ["a"],
            internet: .through(HostRoute(interface: "en0", isTunnel: false)))
        #expect(try JSONDecoder().decode(HostNetworkProblem.self, from: JSONEncoder().encode(problem)) == problem)
        let snapshot = SnapshotRecord(
            name: "off", includesMemory: true,
            hardware: MachineHardware(cpuCount: 2, memorySize: 4 << 30, diskSize: 32 << 30, display: nil),
            withoutNetwork: true, networkPath: .direct)
        #expect(try SnapshotRecord.decode(snapshot.encoded()) == snapshot)
    }

    @Test func warnsForWhatTheWindowAndRunsShow() {
        let warning: [GuestNetwork] = [
            .noAddress, .noDNS(reason: "x"), .isolated(reason: "x"), .tunnelUnchecked(interface: "utun4"),
            .lost(reason: "x"),
        ]
        let quiet: [GuestNetwork] = [.connected, .off, .unchecked(reason: "x")]
        #expect(warning.allSatisfy { $0.warns })
        #expect(!quiet.contains { $0.warns })
    }

    @Test func describesTheClock() {
        #expect(GuestClock.synced(offset: .milliseconds(12)).description == "set; it is 12 ms off")
        #expect(GuestClock.synced(offset: .milliseconds(-12)).isSynced)
        #expect(GuestClock.drifted(offset: .milliseconds(2500), reason: "r").description == "2.5 s off: r")
        #expect(GuestClock.drifted(offset: nil, reason: "r").description == "not set: r")
        #expect(GuestClock.unchecked(reason: "r").description == "unchecked: r")
    }

    @Test func aRunWarnsOnlyForANetworkThatWarnsOrAClockThatDrifted() {
        #expect(GuestReadiness(network: .connected, clock: .synced(offset: .milliseconds(3))).warning == nil)
        #expect(GuestReadiness(network: .off, clock: .synced(offset: .milliseconds(3))).warning == nil)
        let warning = GuestReadiness(network: .noAddress, clock: .drifted(offset: .milliseconds(4000), reason: "r"))
            .warning?.description
        #expect(warning?.hasPrefix("Warning: the guest's network: no address") == true)
        #expect(warning?.contains("the guest's clock: 4.0 s off: r") == true)
    }
}
