import AppKit
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// What the machine may reach: the mode, the presets and the rules, and the footer that says when a change applies
// (ADR-0086 decisions 6 and 15). What the relay costs is the picker's help tag.
struct NetworkAccessSection: View {
    @Bindable var model: MachineSettingsModel
    @Environment(ManagedPolicyModel.self) private var policy: ManagedPolicyModel?
    @State private var addsDestination = false

    var body: some View {
        Section {
            Picker(
                selection: Binding(
                    get: { model.egress.policy.mode },
                    set: { mode in
                        if model.asksBeforeLimiting(to: mode) {
                            askRestart()
                        } else {
                            Task { await model.setEgressMode(mode) }
                        }
                    })
            ) {
                Text("Open", bundle: .module).tag(EgressMode.open)
                    .disabled(model.isAgentSandbox || policy?.allows(.open) == false)
                Text("Allowed Destinations Only", bundle: .module).tag(EgressMode.allowlist)
                    .disabled(policy?.allows(.allowlist) == false)
                Text("Blocked", bundle: .module).tag(EgressMode.blocked)
            } label: {
                Text(MachineSettingsItem.networkAccess.title)
            }
            .pickerStyle(.radioGroup)
            .help(model.relaysWhenLimited ? ConfirmationWords.relaySpeed(machine: model.name) : "")
            .accessibilityIdentifier("settings.egress")
            .settingsItem(.networkAccess)
            if model.egress.policy.mode == .allowlist {
                ForEach(EgressPreset.allCases, id: \.self) { preset in
                    Toggle(
                        isOn: Binding(
                            get: { model.usesPreset(preset) },
                            set: { on in Task { await model.setPreset(preset, on: on) } })
                    ) {
                        Text(MachineSettingsItem(preset).title)
                        Text(verbatim: preset.summary)
                    }
                    .accessibilityIdentifier("settings.egress.preset.\(preset.rawValue)")
                    .settingsItem(MachineSettingsItem(preset))
                }
                DestinationsTable(model: model)
                    .settingsItem(.allowedDestinations)
                HStack(spacing: 0) {
                    Button {
                        addsDestination = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel(Text("Add Destination", bundle: .module))
                    Button {
                        Task { await model.remove(model.selectedRules) }
                    } label: {
                        Image(systemName: "minus")
                    }
                    .accessibilityLabel(Text("Remove Destination", bundle: .module))
                    .disabled(model.selectedRules.isEmpty)
                    Spacer()
                }
                .buttonStyle(.borderless)
                .settingsItem(member: .allowedDestinations)
            }
            SettingProblem(model.error(of: .egress))
            SettingProblem(model.error(of: .restart))
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                if policy?.manages(.requiredEgress) == true {
                    ManagedFooter(identifier: "settings.egress")
                }
                if model.isAgentSandbox {
                    Text("An agent sandbox’s network access is never open.", bundle: .module)
                        .accessibilityIdentifier("settings.egress.sandbox")
                }
                ForEach(model.egressNotes, id: \.self) { note in
                    Text(verbatim: MachineSettingsWords.egressNote(note, of: model.name))
                }
                if model.offersRestart {
                    Button {
                        Task { await model.restart() }
                    } label: {
                        Text("Restart “\(model.name)”", bundle: .module)
                    }
                    .disabled(model.applying.contains(.restart))
                    .accessibilityIdentifier("settings.egress.restart")
                }
            }
            .foregroundStyle(.primary)
        }
        .disabled(model.configuration == nil && !model.isRunning)
        .sheet(isPresented: $addsDestination) {
            AddDestinationSheet(model: model)
        }
        .task { await policy?.refresh() }
    }

    // On the Settings window, which the person changed the mode in.
    private func askRestart() {
        let model = model
        RestartQuestion.ask(machine: model.name, on: NSApp.keyWindow) { answer in
            switch answer {
            case .restart: Task { await model.limitNetwork(restarting: true) }
            case .later: Task { await model.limitNetwork(restarting: false) }
            case .cancel: break
            }
        }
    }
}

// The rules a person wrote, by the rules themselves: a selection whose rule went elsewhere is none.
private struct DestinationsTable: View {
    @Bindable var model: MachineSettingsModel

    var body: some View {
        Table(model.egressRules.map(RuleRow.init), selection: $model.ruleSelection) {
            TableColumn(Text("Destination", bundle: .module)) { row in
                Text(verbatim: MachineSettingsWords.destination(of: row.rule))
            }
            TableColumn(Text("Protocol", bundle: .module)) { row in
                Text(verbatim: MachineSettingsWords.transport(of: row.rule))
            }
            .width(min: 60, ideal: 90)
            TableColumn(Text("Ports", bundle: .module)) { row in
                Text(verbatim: MachineSettingsWords.ports(of: row.rule))
            }
            .width(min: 60, ideal: 90)
        }
        .contextMenu(forSelectionType: EgressRule.self) { rules in
            Button {
                Task { await model.remove(model.egressRules.filter { rules.contains($0) }) }
            } label: {
                Text("Remove", bundle: .module)
            }
            .disabled(rules.isEmpty)
        }
        .onDeleteCommand {
            Task { await model.remove(model.selectedRules) }
        }
        .frame(minHeight: 120)
        .accessibilityIdentifier("settings.egress.rules")
    }
}

private struct RuleRow: Identifiable {
    let rule: EgressRule
    var id: EgressRule { rule }
}

// A destination as `[tcp |udp ]destination[:ports]`, checked as it is typed; Add takes only text it can read
// (ADR-0086).
struct AddDestinationSheet: View {
    let model: MachineSettingsModel
    @State var text = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let check = model.checkDestination(text)
        Form {
            Section {
                TextField(
                    text: $text,
                    prompt: Text("example.com, *.example.com, 10.0.0.0/8 or tcp host:8080", bundle: .module)
                ) {
                    Text("Destination", bundle: .module)
                }
                .accessibilityIdentifier("settings.egress.destination")
                .onSubmit { add(check) }
                if let refused = MachineSettingsWords.destinationRefused(check) {
                    Label {
                        Text(verbatim: refused)
                    } icon: {
                        Image(systemName: "xmark.octagon.fill")
                            .symbolRenderingMode(.multicolor)
                            .accessibilityHidden(true)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("settings.egress.destinationProblem")
                }
            } header: {
                Text("Add Destination", bundle: .module)
            } footer: {
                Text(
                    "A name allows TCP 80 and 443, an address range every port. Add ports after a colon.",
                    bundle: .module
                )
                .foregroundStyle(.primary)
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 360, idealWidth: 440)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button {
                    dismiss()
                } label: {
                    Text("Cancel", bundle: .module)
                }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button {
                    add(check)
                } label: {
                    Text("Add", bundle: .module)
                }
                .disabled(check.rule == nil)
            }
        }
    }

    private func add(_ check: MachineSettingsModel.DestinationCheck) {
        guard let rule = check.rule else { return }
        dismiss()
        Task { await model.allow(rule) }
    }
}

extension MachineSettingsModel.DestinationCheck {
    var rule: EgressRule? {
        if case .rule(let rule) = self { rule } else { nil }
    }
}
