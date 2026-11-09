import Foundation
import OSMatesDomain

// What `osmates code` says of a refusal, and of the machine's network, its credentials and its shares (ADR-0163).
public enum CodeCommandLine {
    public static let sandboxEgress = MachinePreset.agentSandbox.egress(from: .open).policy

    public static func refusal(_ refusal: CodeRefusal) -> String {
        switch refusal {
        case .invalidName(let name):
            MachineConfigurationError.invalidName(name).description
        case .unknownMachine(let name):
            "There is no machine named \(name)."
        case .notInLibrary(let name):
            "\(name) runs from a spec file, not the library; name a library machine with --vm."
        case .notLinux(let name):
            "\(name) isn't a Linux machine; coding agents run in a Linux machine. Leave out --vm to make one."
        case .template(let name):
            "\(name) is a template, which never starts. Leave out --vm to make a machine from the template for agents."
        case .temporary(let name):
            "\(name) is temporary and is deleted once it stops; name a machine that stays with --vm."
        case .owned(let name):
            "\(name) stops once the program that made it exits; name a machine that stays with --vm."
        case .otherFolder(let machine, let folder):
            "\(machine) holds the workspace of \(folder). Open that with `osmates code \(folder)`, or leave out --vm "
                + "to make a machine for this folder."
        case .severalMachines(let folder, let machines):
            "\(machines.joined(separator: ", ")) all hold the workspace of \(folder); name one with --vm."
        case .busy(let name, let state):
            "\(name) is \(state.rawValue); open it again once it runs or has stopped."
        case .noMachine(let folder):
            "No machine holds the workspace of \(folder), so there is no session to undo."
        case .noSession(let name):
            "\(name) has no snapshot of an `osmates code` session to go back to."
        }
    }

    public static func network(_ policy: EgressPolicy, machine: String, agent: CodingAgent) -> [String] {
        var lines: [String]
        switch policy.mode {
        case .open:
            return ["Network: open. Anything in \(machine) reaches the internet and your local network."]
        case .blocked:
            return [
                "Network: blocked. \(agent.title) can't reach its API until you allow it with "
                    + "`osmates vm egress \(machine) --mode allowlist --allow preset:models`."
            ]
        case .allowlist where Set(sandboxEgress.rules).isSubset(of: Set(policy.rules)):
            let presets = EgressPreset.allCases.map(\.summary).joined(separator: "; ")
            let more = policy.rules.filter { !sandboxEgress.rules.contains($0) }
            lines = [
                more.isEmpty
                    ? "Network: the agent sandbox's allowlist: \(presets). Nothing else, not this Mac or your local "
                        + "network."
                    : "Network: the agent sandbox's allowlist: \(presets); and "
                        + more.map(\.description).joined(separator: ", ") + "."
            ]
        case .allowlist:
            lines = [
                "Network: an allowlist of \(policy.rules.count) rule\(policy.rules.count == 1 ? "" : "s"); "
                    + "`osmates vm egress \(machine)` lists them."
            ]
        }
        let missing = agent.signInRules.filter { !policy.rules.contains($0) }
        if !missing.isEmpty {
            let allows = missing.map { "--allow \($0)" }.joined(separator: " ")
            lines.append(
                "To sign in to \(agent.title) with a subscription instead of an API key, allow its sign-in: "
                    + "`osmates vm egress \(machine) \(allows)`.")
        }
        return lines
    }

    public static func credentials(_ agent: CodingAgent, machine: String) -> String {
        "Credentials: \(agent.title) keeps your API key (\(agent.apiKeyVariable)) or sign-in inside \(machine), where "
            + "anything that runs there can read it. OSMates can't keep it on the Mac yet."
    }

    public static func shares(_ shares: [SharedFolder], machine: String) -> String? {
        guard !shares.isEmpty else { return nil }
        let folders = shares.map(\.folder.path).joined(separator: ", ")
        return "Shares: \(machine) also sees these folders of this Mac: \(folders)."
    }
}
