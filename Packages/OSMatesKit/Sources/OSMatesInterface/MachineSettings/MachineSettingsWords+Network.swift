import Foundation
import OSMatesDomain
import OSMatesPresentation

// The Network, Sharing, Snapshots and Agents panes' words.
extension MachineSettingsWords {
    static func reach(of mode: NetworkSpec.Mode?) -> String {
        switch mode {
        case nil:
            String(
                localized: "It reaches the internet through this Mac, and this Mac reaches it at its address.",
                bundle: .module)
        case .shared?:
            String(localized: "Machines on it reach each other, this Mac and the internet.", bundle: .module)
        case .hostOnly?:
            String(localized: "Machines on it reach each other and this Mac, not the internet.", bundle: .module)
        }
    }

    static var namedNetworkRestarts: String {
        String(
            localized:
                "Machines on it lose their connection for a few seconds, and get new addresses, when OSMates’ background service restarts.",
            bundle: .module)
    }

    @MainActor
    static func networkWaits(_ model: MachineSettingsModel) -> String? {
        if model.isSuspended {
            String(
                localized: "“\(model.name)” is suspended. Resume it, then shut it down, to change its network.",
                bundle: .module)
        } else if model.isRunning {
            String(localized: "Shut down “\(model.name)” to change its network.", bundle: .module)
        } else {
            nil
        }
    }

    static func newNetwork(_ mode: NetworkSpec.Mode) -> String {
        switch mode {
        case .shared: String(localized: "New Shared Network", bundle: .module)
        case .hostOnly: String(localized: "New Host-Only Network", bundle: .module)
        }
    }

    static func networkNameTaken(by mode: NetworkSpec.Mode) -> String {
        switch mode {
        case .shared: String(localized: "Other machines use a shared network of this name.", bundle: .module)
        case .hostOnly: String(localized: "Other machines use a host-only network of this name.", bundle: .module)
        }
    }

    static func egressNote(_ note: MachineSettingsModel.EgressNote, of name: String) -> String {
        switch note {
        case .fullSpeedAfterRestart:
            String(localized: "“\(name)” gets its full speed back when it restarts.", bundle: .module)
        case .offUntilRestart:
            String(localized: "Its network is off until OSMates restarts it.", bundle: .module)
        case .appliesAtStart:
            String(localized: "Takes effect when “\(name)” starts.", bundle: .module)
        case .relayed(now: true):
            String(localized: "Every packet of “\(name)” goes through OSMates, which is slower.", bundle: .module)
        case .relayed(now: false):
            String(
                localized:
                    "With Allowed Destinations Only, every packet of “\(name)” goes through OSMates, which is slower.",
                bundle: .module)
        case .reaches(let reach): self.reach(reach)
        case .reachesAfterRestart(let reach):
            String(localized: "After a restart: \(self.reach(reach))", bundle: .module)
        case .reachesAtStart(let reach):
            String(localized: "When it starts: \(self.reach(reach))", bundle: .module)
        }
    }

    static func reach(_ reach: MacReach) -> String {
        switch reach {
        case .allButLoopback:
            String(localized: "It reaches this Mac’s services at every address but loopback.", bundle: .module)
        case .onlyHostRules:
            String(localized: "It reaches this Mac only through its host rules, never its loopback.", bundle: .module)
        case .none: String(localized: "It reaches none of this Mac’s services.", bundle: .module)
        case .kernel:
            String(
                localized:
                    "macOS drops its packets to 127.0.0.0/8, but services on ::1 can receive its datagrams and services on other loopback addresses its connections.",
                bundle: .module)
        }
    }

    static func preset(_ preset: EgressPreset) -> String {
        switch preset {
        case .packages: String(localized: "Package Registries", bundle: .module)
        case .github: String(localized: "GitHub", bundle: .module)
        case .models: String(localized: "Model APIs", bundle: .module)
        }
    }

    static func destination(of rule: EgressRule) -> String {
        switch rule.destination {
        case .name(let pattern): pattern.description
        case .addresses(let range): range.description
        case .host: String(localized: "This Mac", bundle: .module)
        case .preset(let preset): self.preset(preset)
        }
    }

    // A name without ports is TCP 80 and 443; anything else, both protocols (ADR-0086).
    static func transport(of rule: EgressRule) -> String {
        if let transport = rule.transport { return transport.rawValue.uppercased() }
        if case .name = rule.destination, rule.ports == nil { return "TCP" }
        return String(localized: "TCP and UDP", bundle: .module)
    }

    static func ports(of rule: EgressRule) -> String {
        if let ports = rule.ports { return ports.map(\.description).joined(separator: ", ") }
        if case .name = rule.destination { return "80, 443" }
        return String(localized: "All", bundle: .module)
    }

    static func destinationRefused(_ check: MachineSettingsModel.DestinationCheck) -> String? {
        switch check {
        case .blank, .rule: nil
        case .allowed(let rule):
            String(localized: "“\(rule.description)” is allowed already.", bundle: .module)
        case .refused(let error):
            String(localized: "OSMates can’t read this destination: \(clause(of: error)).", bundle: .module)
        }
    }

    // The domain's words without their own period, which the sentence ends.
    private static func clause(of error: EgressRuleError) -> String {
        var clause = error.description
        while clause.hasSuffix(".") { clause.removeLast() }
        return clause
    }

    // The Mac's end of a forward, then where it goes in the machine.
    static func forwardFrom(_ forward: PortForward) -> String {
        forward.transport == .udp
            ? String(localized: "localhost:\(String(forward.hostPort)) (UDP)", bundle: .module)
            : "localhost:\(forward.hostPort)"
    }

    static func forwardTo(_ forward: PortForward) -> String {
        String(localized: "To \(forward.guest.endpoint(forward.guestPort)) in the machine", bundle: .module)
    }

    static func forwardState(_ status: ForwardStatus) -> String {
        switch status.state {
        case .listening where status.connections > 0:
            String(
                AttributedString(
                    localized: "Listening, ^[\(status.connections) connection](inflect: true)", bundle: .module
                ).characters)
        case .listening: String(localized: "Listening", bundle: .module)
        case .unavailable(let reason): String(localized: "Not listening: \(reason)", bundle: .module)
        case .stopped: String(localized: "Once it runs", bundle: .module)
        }
    }

    static func readOnly(of share: String) -> String {
        String(localized: "Read Only for “\(share)”", bundle: .module, comment: "A shared folder's Read Only switch")
    }

    static func unmounted(_ reason: String) -> String {
        String(localized: "The machine hasn’t mounted it: \(reason)", bundle: .module)
    }

    static func keepCount(_ keep: Int) -> String {
        String(localized: "\(keep) of each kind", bundle: .module)
    }

    static func keepQuestion(_ keep: Int) -> String {
        String(localized: "Keep \(keep) of each kind?", bundle: .module)
    }

    static func keepConsequence(deletes: Int, of name: String) -> String {
        String(
            AttributedString(
                localized:
                    "OSMates deletes ^[\(deletes) automatic snapshot](inflect: true) of “\(name)” now. You can’t undo this action.",
                bundle: .module
            ).characters)
    }

    static func automaticSnapshots(size: UInt64) -> String {
        String(
            localized:
                "Automatic snapshots use about \(Formats.fileSize(size)). An agent’s session always begins with a snapshot of the disks, and the last 3 are kept. Keep also counts the snapshots agents take, and those taken before a machine’s first start on a new version of OSMates.",
            bundle: .module)
    }

    static func recordings(_ count: Int?) -> String? {
        switch count {
        case nil: nil
        case 0?: String(localized: "None yet", bundle: .module)
        case let count?:
            String(AttributedString(localized: "^[\(count) recording](inflect: true)", bundle: .module).characters)
        }
    }

    static func recordingsProblem(_ problem: any Error, of name: String) -> String {
        String(
            localized: "OSMates can’t read the recordings of “\(name)”: \(Explanation(problem).description)",
            bundle: .module)
    }
}
