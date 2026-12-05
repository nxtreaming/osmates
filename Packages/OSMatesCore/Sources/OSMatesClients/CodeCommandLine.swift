import Foundation
import OSMatesDomain

// What `osmates code` says of a refusal, the machine's network, the harness's API key and its shares (ADR-0163).
public enum CodeCommandLine {
    public static let sandboxEgress = MachinePreset.agentSandbox.egress(from: .open).policy

    public static func refusal(_ refusal: CodeRefusal) -> String {
        switch refusal {
        case .invalidName(let name, let problem):
            MachineConfigurationError.invalidName(name, problem).description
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
                    + "`osmates vm egress \(ShellWords.machine(machine)) --mode allowlist --allow preset:models`."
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
                    + "`osmates vm egress \(ShellWords.machine(machine))` lists them."
            ]
        }
        let missing = agent.signInRules.filter { !policy.rules.contains($0) }
        if !missing.isEmpty {
            let allows = missing.map { "--allow \($0)" }.joined(separator: " ")
            lines.append(
                "To sign in to \(agent.title) with a subscription instead of an API key, allow its sign-in: "
                    + "`osmates vm egress \(ShellWords.machine(machine)) \(allows)`.")
        }
        return lines
    }

    // `granted` is the credential with its grant on the machine alone; `allowed`, what the open added to its network.
    public static func credentials(
        _ credential: CodeCredential, granted: CredentialSummary?, allowed: [EgressRule] = [], agent: CodingAgent,
        machine: String
    ) -> [String] {
        let variable = agent.apiKeyVariable
        var lines: [String]
        if let granted, let grant = granted.grants.first(where: { $0.machine == machine }) {
            var hosts: [String] = []
            for host in granted.uses.map(\.host.description) where !hosts.contains(host) {
                hosts.append(host)
            }
            let lasts =
                if case .kept = credential {
                    "Your grant lasts \(grant.expiry), and opens leave it as it is."
                } else {
                    "The grant lasts \(grant.expiry), and each open renews it."
                }
            lines = [
                "Credentials: \(agent.title) gets a placeholder in $\(variable), and OSMates puts credential "
                    + "\(granted.name)'s key in its place on the way to \(hosts.joined(separator: ", ")). The key stays "
                    + "in this Mac's Keychain. \(lasts)"
            ]
        } else {
            lines = [
                "Credentials: \(agent.title) keeps your API key (\(variable)) or sign-in inside \(machine), where "
                    + "anything that runs there can read it.",
                reason(credential, agent: agent, machine: machine),
            ]
        }
        if !allowed.isEmpty {
            lines.append(
                "Allowed " + allowed.map(\.description).joined(separator: ", ") + " in \(machine)'s network access.")
        }
        return lines
    }

    static func reason(_ credential: CodeCredential, agent: CodingAgent, machine: String) -> String {
        let variable = agent.apiKeyVariable
        let use = agent.apiKeyUse
        switch credential {
        case .grant(let request, _):
            return "OSMates granted credential \(request.credential), but \(machine) doesn't list the grant."
        case .kept(let summary):
            return "Credential \(summary.name) is granted to \(machine), but \(machine) doesn't list the grant."
        case .none(let name):
            return "To keep an API key on this Mac instead, add it once, and the next open grants it: "
                + "`osmates credential add \(name) \(options(for: use)) --variable \(variable)`."
        case .unusable(let name, .otherVariable(let other)):
            return "Credential \(name) goes to \(use.host) in \(use.place), but under "
                + (other.map { "$\($0)" } ?? "no variable") + ", not $\(variable): "
                + "`osmates credential change \(name) --variable \(variable)`, then open again."
        case .unusable(let name, .notForHarness):
            return "Credential \(name) holds $\(variable) but doesn't go to \(use.host) in \(use.place), where "
                + "\(agent.title) sends the key: `osmates credential change \(name) \(options(for: use))` sends it "
                + "there instead, and asks for the key again."
        case .unusable(let name, .blocked):
            return "Credential \(name) can't be granted while \(machine)'s network access is blocked."
        case .unusable(let name, .refused(.unfiltered)):
            return "Credential \(name) can't be granted while \(machine)'s network access is open, since its "
                + "connections don't pass through OSMates. It can with Allowed Destinations Only, such as the "
                + "agent sandbox's allowlist: `osmates vm egress \(ShellWords.machine(machine)) --mode allowlist "
                + EgressPreset.allCases.map { "--allow preset:\($0.rawValue)" }.joined(separator: " ")
                + "`, then `osmates vm restart \(ShellWords.machine(machine))`."
        case .unusable(let name, .refused(.hostNotAllowed(let host))):
            return "Credential \(name) goes to \(host), which \(machine)'s network access doesn't allow: "
                + "`osmates vm egress \(ShellWords.machine(machine)) --allow \(host)`, then open again."
        case .failed(let problem):
            return "OSMates couldn't grant a credential for it: \(problem)"
        }
    }

    static func options(for use: CredentialUse) -> String {
        switch use.place {
        case .header(let field, nil): "--host \(use.host) --header \(field)"
        case .header(let field, let prefix?):
            "--host \(use.host) --header \(field) --prefix \(ShellWords.quoted(prefix))"
        case .basic: "--basic-host \(use.host)"
        case .query(let parameter): "--host \(use.host) --query \(parameter)"
        }
    }

    public static func shares(_ shares: [SharedFolder], machine: String) -> String? {
        guard !shares.isEmpty else { return nil }
        let folders = shares.map(\.folder.path).joined(separator: ", ")
        return "Shares: \(machine) also sees these folders of this Mac: \(folders)."
    }
}
