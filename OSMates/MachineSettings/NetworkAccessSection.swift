import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// What the machine may reach: the mode, the presets and the rules, and the footers that say when a change applies and
// what Allowed Destinations Only costs (ADR-0086 decisions 6 and 15).
struct NetworkAccessSection: View {
    let model: MachineSettingsModel
    @State private var addsDestination = false
    @State private var asksRestart = false
    @State private var selection: Set<String> = []

    var body: some View {
        Section {
            Picker(
                "Network Access",
                selection: Binding(
                    get: { model.egress.policy.mode },
                    set: { mode in
                        if model.asksBeforeLimiting(to: mode) {
                            asksRestart = true
                        } else {
                            Task { await model.setEgressMode(mode) }
                        }
                    })
            ) {
                Text("Open").tag(EgressMode.open)
                Text("Allowed Destinations Only").tag(EgressMode.allowlist)
                Text("Blocked").tag(EgressMode.blocked)
            }
            .pickerStyle(.radioGroup)
            .accessibilityIdentifier("settings.egress")
            if model.egress.policy.mode == .allowlist {
                ForEach(EgressPreset.allCases, id: \.self) { preset in
                    Toggle(
                        isOn: Binding(
                            get: { model.usesPreset(preset) },
                            set: { on in
                                Task { await model.setPreset(preset, on: on) }
                            })
                    ) {
                        Text(Self.title(of: preset))
                        Text(preset.summary)
                    }
                }
                Table(model.egressRules.map(RuleRow.init), selection: $selection) {
                    TableColumn("Destination") { row in Text(Self.destination(of: row.rule)) }
                    TableColumn("Protocol") { row in
                        Text(row.rule.transport?.rawValue.uppercased() ?? Self.defaultProtocol(of: row.rule))
                    }
                    .width(min: 60, ideal: 70)
                    TableColumn("Ports") { row in Text(Self.ports(of: row.rule)) }.width(min: 60, ideal: 90)
                }
                .frame(minHeight: 120)
                .accessibilityIdentifier("settings.egress.rules")
                HStack(spacing: 0) {
                    Button {
                        addsDestination = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("Add Destination")
                    Button {
                        let rules = model.egressRules.filter { selection.contains($0.description) }
                        selection = []
                        Task { await model.remove(rules) }
                    } label: {
                        Image(systemName: "minus")
                    }
                    .accessibilityLabel("Remove Destination")
                    .disabled(selection.isEmpty)
                }
                .buttonStyle(.borderless)
            }
            ErrorText(error: model.error(of: .egress) ?? model.error(of: .restart))
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(model.egressFooter, id: \.self) { line in
                    Text(line).foregroundStyle(.secondary)
                }
                if model.offersRestart {
                    Button("Restart \(model.name)") { Task { await model.restart() } }
                }
            }
        }
        .disabled(model.configuration == nil && !model.isRunning)
        .sheet(isPresented: $addsDestination) {
            AddDestinationSheet { rule in Task { await model.allow(rule) } }
        }
        .alert(
            "Restart “\(model.name)” to limit its network?", isPresented: $asksRestart
        ) {
            Button("Restart") {
                Task {
                    await model.setEgressMode(.allowlist)
                    await model.restart()
                }
            }
            .keyboardShortcut(.defaultAction)
            Button("Restart Later") { Task { await model.setEgressMode(.allowlist) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                "\(model.name)’s network turns off now. Allowed Destinations Only takes effect when OSMates restarts \(model.name); restarting from inside \(model.name) does not apply it. Programs in \(model.name) quit as it shuts down. \(model.relayCost)"
            )
        }
    }

    static func title(of preset: EgressPreset) -> String {
        switch preset {
        case .packages: String(localized: "Package registries")
        case .github: String(localized: "GitHub")
        case .models: String(localized: "Model APIs")
        }
    }

    static func destination(of rule: EgressRule) -> String {
        switch rule.destination {
        case .name(let pattern): pattern.description
        case .addresses(let range): range.description
        case .host: String(localized: "This Mac")
        case .preset(let preset): title(of: preset)
        }
    }

    static func defaultProtocol(of rule: EgressRule) -> String {
        if case .name = rule.destination, rule.ports == nil { return "TCP" }
        return String(localized: "TCP and UDP")
    }

    static func ports(of rule: EgressRule) -> String {
        if let ports = rule.ports { return ports.map(\.description).joined(separator: ", ") }
        if case .name = rule.destination { return "80, 443" }
        return String(localized: "All")
    }
}

private struct RuleRow: Identifiable {
    let rule: EgressRule
    var id: String { rule.description }
}

// A destination as `[tcp |udp ]destination[:ports]`, checked as it is typed (ADR-0086).
struct AddDestinationSheet: View {
    let add: (EgressRule) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""

    var body: some View {
        Form {
            TextField(
                "Destination", text: $text, prompt: Text("example.com, *.example.com, 10.0.0.0/8 or tcp host:8080")
            )
            .accessibilityIdentifier("settings.egress.destination")
            if let problem {
                Text(problem).font(.caption).foregroundStyle(.red)
            } else {
                Text("A name allows TCP 80 and 443, an address range every port. Add ports after a colon.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 420)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Add") {
                    guard let rule = try? EgressRule(text) else { return }
                    add(rule)
                    dismiss()
                }
                .disabled(text.isEmpty || problem != nil)
            }
        }
    }

    private var problem: String? {
        guard !text.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        do {
            _ = try EgressRule(text)
            return nil
        } catch {
            return error.description
        }
    }
}
