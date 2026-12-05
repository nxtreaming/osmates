import Foundation
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// How to reach a machine: the address ssh dials and the command, a terminal or VS Code on it (ADR-0056), ssh by
// name's Turn On… to Settings, and the guest agent with its fix when it never answered (ADR-0090, ADR-0117).
struct OverviewConnect: View {
    @Environment(\.libraryHandlers) private var handlers
    @Environment(\.overviewHandlers) private var overview
    let facts: MachineOverviewFacts

    var body: some View {
        let entry = facts.entry
        let agent = entry.state == .running ? facts.info?.agent : nil
        let neverAnswered = facts.info?.agentNeverAnswered == true ? entry.configuration : nil
        if entry.isInLibrary || agent != nil || neverAnswered != nil {
            Section(String(localized: "Connect", bundle: .module)) {
                if entry.isInLibrary {
                    ssh
                } else if let addresses = agent?.guest?.addresses, !addresses.isEmpty {
                    ValueRow(addresses.map(\.address).joined(separator: ", ")) {
                        Text("Addresses", bundle: .module)
                    }
                }
                if let agent {
                    // A library machine's is its own; a spec file's run shows the guest's (ADR-0235).
                    if !entry.isInLibrary, let hostName = agent.guest?.hostname {
                        ValueRow(hostName) { Text("Host Name", bundle: .module) }
                    }
                    ValueRow(OverviewWords.agent(agent), identifier: "overview.agentStatus") {
                        Text("Guest Agent", bundle: .module)
                    }
                    .help(agent.identity == nil ? agent.problem?.description ?? "" : "")
                    if let allowed = agent.session?.isAccessibilityAllowed {
                        accessibility(allowed, guest: agent.guest)
                    }
                }
                if let configuration = neverAnswered {
                    install(configuration)
                }
            }
        }
    }

    @ViewBuilder private var ssh: some View {
        let entry = facts.entry
        if let hostName = entry.hostName {
            ValueRow(hostName, identifier: "overview.hostName") { Text("Host Name", bundle: .module) }
        }
        ValueRow(address, identifier: "overview.address") { Text("Address", bundle: .module) }
        if let others = otherAddresses {
            ValueRow(others) { Text("Other Addresses", bundle: .module) }
        }
        CopyableRow(
            label: Text("SSH Command", bundle: .module), text: facts.ssh.command, identifier: "overview.ssh.command")
        if !facts.ssh.byName {
            LabeledContent {
                Button(String(localized: "Turn On…", bundle: .module)) { overview.turnOnSSHByName() }
                    .help(String(localized: "Open Settings at ssh by Name", bundle: .module))
                    .accessibilityIdentifier("overview.ssh.turnOn")
            } label: {
                Text("Reach it by name with ssh", bundle: .module)
                Text("ssh, scp and editors then reach it as \(facts.ssh.hostName).", bundle: .module)
                    .foregroundStyle(.primary)
            }
        }
        ButtonRow {
            ForEach(facts.items([.openTerminal], offers: handlers.offers)) { item in
                MachineActionButton(item: item, entry: entry)
                    .disabled(facts.ssh.isOpening)
            }
            if facts.ssh.hasVSCode {
                vsCode
            }
            if facts.ssh.isOpening {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel(Text("Opening", bundle: .module))
            }
        }
        if let note = OverviewWords.sshNote(entry) {
            Text(verbatim: note)
                .accessibilityIdentifier("overview.ssh.note")
        }
    }

    // VS Code's Remote-SSH reads ~/.ssh/config, so it reaches the machine only by name.
    private var vsCode: some View {
        let item = facts.actions.item(.openVSCode)
        let help =
            if !facts.ssh.byName {
                String(localized: "VS Code reaches the machine by name: turn on ssh by name first.", bundle: .module)
            } else {
                item.refusal.flatMap { OverviewWords.reason($0, of: facts.entry) } ?? item.action.help
            }
        return Button(MachineAction.openVSCode.title) { handlers.perform(.openVSCode, facts.entry) }
            .disabled(!item.isEnabled || !facts.ssh.byName || facts.ssh.isOpening || !handlers.isAvailable)
            .help(help)
            .accessibilityIdentifier("overview.openVSCode")
    }

    private var address: String {
        if let address = facts.ssh.address { return address.description }
        return facts.entry.canOpenSSH
            ? String(localized: "None yet", bundle: .module)
            : String(localized: "Shown while it runs", bundle: .module)
    }

    private var otherAddresses: String? {
        guard facts.entry.state == .running, let addresses = facts.info?.agent?.guest?.addresses else { return nil }
        let others = addresses.map(\.address).filter { $0 != facts.ssh.address?.description }
        return others.isEmpty ? nil : others.joined(separator: ", ")
    }

    // A person allows OSMates Agent in the guest's own settings; its clones keep it (ADR-0081).
    @ViewBuilder private func accessibility(_ allowed: Bool, guest: GuestInfo?) -> some View {
        if allowed {
            ValueRow(String(localized: "Allowed", bundle: .module)) { Text("Accessibility", bundle: .module) }
        } else {
            let pane = guest.flatMap(MacAccessibilityPane.init(guest:))
            LabeledContent {
                Text("Not Allowed", bundle: .module)
                    .foregroundStyle(.primary)
            } label: {
                Text("Accessibility", bundle: .module)
                Text(
                    "Allow OSMates Agent in the machine’s \(MacAccessibilityPane.path(of: pane)). Its clones keep it.",
                    bundle: .module
                )
                .foregroundStyle(.primary)
            }
            .accessibilityIdentifier("overview.accessibility")
        }
    }

    @ViewBuilder private func install(_ configuration: MachineDetails) -> some View {
        let hint = OverviewWords.agentInstall(
            configuration.operatingSystem, imported: configuration.takesAgentFromDisc)
        LabeledContent {
        } label: {
            Text("Guest Agent Not Installed", bundle: .module)
            Text(verbatim: hint.explanation)
                .foregroundStyle(.primary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("overview.agentInstall")
        if let command = hint.command {
            CopyableRow(
                label: Text("Command", bundle: .module), text: command, identifier: "overview.agentInstall.command")
        }
    }
}
