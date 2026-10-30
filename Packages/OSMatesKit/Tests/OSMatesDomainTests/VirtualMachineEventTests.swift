import Foundation
import OSMatesDomain
import Testing

@Suite struct VirtualMachineEventTests {
    // Lifecycle, leases, workspaces and the guest's network reach the audit trail; the screen, the agent's chatter and
    // the disks' housekeeping do not (ADR-0098 point 2).
    @Test func auditsLifecycleLeasesWorkspacesAndNetworkOnly() {
        let audited: [VirtualMachineEvent.Kind] = [
            .state(.running, detail: nil), .created, .deleted, .creationStarted, .restarted(inARow: 2),
            .suspensionDiscarded, .controlStarted(holder: "claude"), .controlEnded(holder: "claude", reason: .released),
            .personTookControl, .keptCloneUnseen, .workspacePushed(folder: "/Users/dat/p", guestPath: "/home/p"),
            .workspaceKept(reason: "stopped"), .workspaceForgotten(reason: "deleted"), .networkChanged(.connected),
            .notStartedAtLogin(Explanation(problem: "p")),
        ]
        for kind in audited {
            #expect(kind.audited != nil, "\(kind)")
        }
        let left: [VirtualMachineEvent.Kind] = [
            .agentConnected(agent: "1.0"), .loginScreen, .signedIn(user: "dat"), .locked, .snapshotsChanged,
            .settingsChanged, .diskCounted(extents: 3), .forwardRefused(forward: "8080", reason: "x"),
            .sharesMounted(root: "/mnt", remounted: false), .agentLost,
        ]
        for kind in left {
            #expect(kind.audited == nil, "\(kind)")
        }
        // The microphone's settled states say when a machine listened; a sound problem is not a decision (ADR-0099).
        let microphone = VirtualMachineEvent.Kind.microphone(.live).audited
        #expect(microphone?.op == "microphone" && microphone?.detail["state"] == "live")
        #expect(VirtualMachineEvent.Kind.soundUnavailable(reason: "no device").audited == nil)
        #expect(VirtualMachineEvent.Kind.state(.failed, detail: "a\nb").audited?.detail["detail"] == "a\\nb")
        #expect(VirtualMachineEvent.Kind.controlEnded(holder: "c", reason: .released).audited?.op == "controlEnded")
        let network = VirtualMachineEvent.Kind.networkChanged(.isolated(reason: "no route")).audited
        #expect(network?.op == "networkChanged" && network?.detail["network"] == "no internet: no route")
    }

    // ADR-0111: the worker's answer to whether it can suspend the machine now reaches osmatesd's listing.
    @Test func saysWhetherTheMachineCanBeSuspended() throws {
        let event = VirtualMachineEvent(
            sequence: 3, machine: VirtualMachineID(), name: "dev", date: Date(timeIntervalSince1970: 1_790_000_000),
            kind: .suspendable(true))
        #expect(try JSONDecoder().decode(VirtualMachineEvent.self, from: JSONEncoder().encode(event)) == event)
        #expect(VirtualMachineEvent.Kind.suspendable(true).description == "the machine can be suspended now")
        #expect(VirtualMachineEvent.Kind.suspendable(false).description == "the machine cannot be suspended now")
        let audited = VirtualMachineEvent.Kind.suspendable(false).audited
        #expect(audited?.op == "suspendable" && audited?.detail["can"] == AuditValue(false))
    }

    // ADR-0123 point 10: a machine left out of the person's login, with why, which the audit trail keeps.
    @Test func saysWhyAMachineDidNotStartAtLogin() throws {
        let explanation = Explanation(
            problem: "Starting dev at login would leave the Mac less than 4 GiB of memory.",
            suggestion: "Start it later.",
            actions: [.start(machine: "dev", withoutNetwork: false, queue: false)], kind: .temporary)
        let event = VirtualMachineEvent(
            sequence: 4, machine: VirtualMachineID(), name: "dev", date: Date(timeIntervalSince1970: 1_790_000_000),
            kind: .notStartedAtLogin(explanation))
        #expect(try JSONDecoder().decode(VirtualMachineEvent.self, from: JSONEncoder().encode(event)) == event)
        #expect(
            event.kind.description
                == "not started at login: Starting dev at login would leave the Mac less than 4 GiB of memory. "
                + "Start it later.")
        let audited = event.kind.audited
        #expect(audited?.op == "notStartedAtLogin")
        #expect(audited?.detail["reason"] == AuditValue(explanation.description))
    }
}
