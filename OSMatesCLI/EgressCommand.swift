import ArgumentParser
import Foundation
import OSMatesApplication
import OSMatesClients
import OSMatesDomain
import OSMatesMCP

extension VirtualMachineCommand {
    // The person widens and narrows; an agent only narrows, through vm_egress (ADR-0086 decision 13).
    struct Egress: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            abstract: "Show or change what a machine may reach on the network.",
            discussion: """
                --mode open lets everything out; allowlist only what a rule allows; blocked nothing. A rule is \
                [tcp |udp ]destination[:ports]: a name, *.name for the names under it, an address range, host for \
                this Mac, or preset:packages, preset:github or preset:models. Without ports a name allows TCP 80 and \
                443, and a range every port. A running Linux or macOS machine on the framework's NAT or a shared \
                network takes blocked and open at once; an allowlist turns its network off now and applies when OSMates restarts it, with \
                `osmates vm restart`. Inside a run that started limited, every change applies at once. A stopped \
                machine takes the change at its next start. A clone made with --preset agent-sandbox is never open.
                """)

        @Argument(help: "The machine's name or identifier.")
        var machine: String

        @Option(help: "open, allowlist or blocked.")
        var mode: EgressModeArgument?

        @Option(help: ArgumentHelp("A destination to allow; repeat for more.", valueName: "rule"))
        var allow: [String] = []

        @Option(help: ArgumentHelp("A destination to allow no longer; repeat for more.", valueName: "rule"))
        var remove: [String] = []

        @OptionGroup var output: OutputOptions<EgressStatus>

        func run() async throws {
            let service = makeService()
            let adding = try allow.map(EgressRules.parse)
            let removing = try remove.map(EgressRules.parse)
            // Rules first, so that an allowlist set in the same call starts with them.
            var edits: [EgressEdit] = []
            if !removing.isEmpty { edits.append(.remove(removing)) }
            if !adding.isEmpty { edits.append(.allow(adding)) }
            if let mode { edits.append(.mode(mode.mode)) }
            var info = try await service.info(of: machine)
            var applied: EgressApplied?
            for edit in edits {
                info = try await service.change(.egress(edit), of: machine)
                applied = info.egress?.applied ?? applied
            }
            guard var status = info.egress else {
                throw ValidationError("\(machine) did not say its network access.")
            }
            status.applied = applied
            if output.json {
                try output.printJSON(status)
                return
            }
            for line in VirtualMachineToolbox.describe(status, machine: info.status.name, restart: .commandLine) {
                print(line)
            }
        }
    }

    struct Restart: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            abstract: "Shut a library machine down and start it again, with its window and network choice.",
            discussion: """
                The guest shuts down as with `vm stop`, then the machine starts from its disk, which applies a \
                network access that waits for a restart. A restart from inside the guest keeps the run as it is. A \
                start, stop, suspend, revert or delete meanwhile cancels it. A machine from a spec file has none: stop it \
                and start it again from its file.
                """)

        @Argument(help: "The machine's name or identifier.")
        var machine: String

        @OptionGroup var output: OutputOptions<VirtualMachineStatus>

        func run() async throws {
            let status = try await makeService().restartMachine(named: machine)
            if output.json {
                try output.printJSON(status)
                return
            }
            print("Restarted \(status.name).")
        }
    }
}

struct EgressModeArgument: ExpressibleByArgument {
    var mode: EgressMode

    init?(argument: String) {
        guard let mode = EgressMode(rawValue: argument) else { return nil }
        self.mode = mode
    }

    static var allValueStrings: [String] { EgressMode.allCases.map(\.rawValue) }
}

enum EgressRules {
    static func parse(_ text: String) throws -> EgressRule {
        do {
            return try EgressRule(text)
        } catch {
            throw ServiceError.invalidEgressRule(rule: text, reason: error.description)
        }
    }

    // `--egress` and `--allow` of create and clone.
    static func policy(mode: EgressModeArgument?, allow: [String]) throws -> EgressPolicy? {
        guard mode != nil || !allow.isEmpty else { return nil }
        let policy = EgressPolicy(mode: mode?.mode ?? .allowlist, rules: try allow.map(parse))
        do {
            try policy.validate()
        } catch {
            throw ServiceError.invalidEgressRule(rule: allow.joined(separator: ", "), reason: error.description)
        }
        return policy
    }
}
