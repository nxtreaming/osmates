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
                "turn the firewall on in System Settings > Network > Firewall, turn on Enable stealth mode in its "
                    + "Options, then restart the Mac."))
        problem.firewall = ["Firewall is enabled. (State = 1)", "Firewall stealth mode is on"]
        problem.internet = .through(HostRoute(interface: "utun4", isTunnel: true))
        #expect(problem.isFirewallOn == true && problem.isStealthModeOn == true)
        #expect(problem.description.contains("through utun4, a tunnel such as a VPN."))
        #expect(problem.description.hasSuffix("Restart the Mac, or start the machine without a network."))
        problem.firewall = []
        problem.internet = .noRoute
        #expect(problem.isFirewallOn == nil && problem.isStealthModeOn == nil)
        #expect(problem.description.contains("The Mac has no route to the internet."))
        #expect(problem.description.contains("If the firewall or its stealth mode is off, turn the firewall on"))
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

    @Test func roundTripsThroughJSON() throws {
        let problem = HostNetworkProblem(
            step: .startMachine, cause: .refused(status: 1001, meaning: "general failure"), firewall: ["a"],
            internet: .through(HostRoute(interface: "en0", isTunnel: false)))
        #expect(try JSONDecoder().decode(HostNetworkProblem.self, from: JSONEncoder().encode(problem)) == problem)
        let snapshot = SnapshotRecord(
            name: "off", includesMemory: true,
            hardware: MachineHardware(cpuCount: 2, memorySize: 4 << 30, diskSize: 32 << 30, display: nil),
            withoutNetwork: true)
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
        #expect(GuestClock.synced(offsetMilliseconds: 12).description == "set; it is 12 ms off")
        #expect(GuestClock.synced(offsetMilliseconds: -12).isSynced)
        #expect(GuestClock.drifted(offsetMilliseconds: 2500, reason: "r").description == "2.5 s off: r")
        #expect(GuestClock.drifted(offsetMilliseconds: nil, reason: "r").description == "not set: r")
        #expect(GuestClock.unchecked(reason: "r").description == "unchecked: r")
    }

    @Test func aRunWarnsOnlyForANetworkThatWarnsOrAClockThatDrifted() {
        #expect(GuestReadiness(network: .connected, clock: .synced(offsetMilliseconds: 3)).warning == nil)
        #expect(GuestReadiness(network: .off, clock: .synced(offsetMilliseconds: 3)).warning == nil)
        let warning = GuestReadiness(network: .noAddress, clock: .drifted(offsetMilliseconds: 4000, reason: "r"))
            .warning?.description
        #expect(warning?.hasPrefix("Warning: the guest's network: no address") == true)
        #expect(warning?.contains("the guest's clock: 4.0 s off: r") == true)
    }
}
