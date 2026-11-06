import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// Private NAT, or a shared or host-only network machines join by name; the MAC address stays (ADR-0010, ADR-0148).
struct NetworkPane: View {
    let model: MachineSettingsModel
    @State private var showsNewNetwork = false
    @State private var newNetwork = ""

    var body: some View {
        Form {
            Section {
                Picker(
                    "Network",
                    selection: Binding(
                        get: { model.network.network?.mode },
                        set: { mode in Task { await model.setNetwork(mode.map(model.network(for:)) ?? .nat) } })
                ) {
                    Text("Private (NAT)").tag(NetworkSpec.Mode?.none)
                    Text("Shared with other machines").tag(NetworkSpec.Mode?.some(.shared))
                    Text("Host-only").tag(NetworkSpec.Mode?.some(.hostOnly))
                }
                .pickerStyle(.radioGroup)
                .accessibilityIdentifier("settings.network")
                if let network = model.network.network {
                    Picker(
                        network.mode == .hostOnly ? "Host-Only Network" : "Shared Network",
                        selection: Binding(
                            get: { network.name },
                            set: { picked in Task { await model.setNetwork(NetworkChoice(network.mode, name: picked)) }
                            })
                    ) {
                        ForEach(model.knownNetworks(network.mode), id: \.self) { name in
                            Text(name).tag(name)
                        }
                    }
                    .accessibilityIdentifier("settings.network.name")
                    Button("New Network…") { showsNewNetwork = true }
                    Text(
                        network.mode == .hostOnly
                            ? "Machines on it reach each other and this Mac, not the internet."
                            : "Machines on it reach each other, this Mac and the internet."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    Text(
                        "Machines on it lose their connection for a few seconds, and get new addresses, when OSMates’ background service restarts."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                ErrorText(error: model.error(of: .network))
            } footer: {
                if model.isRunning {
                    Text("Shut down \(model.name) to change its network.")
                        .foregroundStyle(.secondary)
                } else if model.isSuspended {
                    Text("\(model.name) is suspended: resume it and shut it down to change its network.")
                        .foregroundStyle(.secondary)
                }
            }
            .disabled(!model.isHardwareEditable)
            NetworkAccessSection(model: model)
            Section {
                if let address = model.configuration?.network?.macAddress {
                    LabeledContent("MAC Address") {
                        Text(address.description)
                            .textSelection(.enabled)
                    }
                }
                LabeledContent("Addresses") {
                    if let addresses = model.info?.agent?.guest?.addresses, !addresses.isEmpty {
                        Text(addresses.map(\.address).joined(separator: ", "))
                            .textSelection(.enabled)
                    } else {
                        Text(model.isRunning ? "None yet" : "Shown while the machine runs")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            // Forwards change through the command line and agents, which ask the person for each (ADR-0084).
            Section {
                if model.forwards.isEmpty {
                    Text("None")
                        .foregroundStyle(.secondary)
                }
                ForEach(model.forwards, id: \.forward.key) { status in
                    LabeledContent {
                        ForwardState(status: status)
                    } label: {
                        Text(AgentText.forward(status.forward))
                            .textSelection(.enabled)
                    }
                }
            } header: {
                Text("Forwarded Ports")
            } footer: {
                Text(
                    """
                    Only this Mac reaches them. Change them with `osmates vm set \(model.name) --forward` or \
                    `--unforward`.
                    """
                )
                .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $showsNewNetwork) {
            Form {
                TextField("Name", text: $newNetwork)
            }
            .formStyle(.grouped)
            .frame(width: 300)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { showsNewNetwork = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Use") {
                        showsNewNetwork = false
                        let name = newNetwork.trimmingCharacters(in: .whitespaces)
                        guard !name.isEmpty else { return }
                        let mode = model.network.network?.mode ?? .shared
                        Task { await model.setNetwork(NetworkChoice(mode, name: name)) }
                    }
                }
            }
        }
    }

}

private struct ForwardState: View {
    let status: ForwardStatus

    var body: some View {
        switch status.state {
        case .listening where status.connections > 0:
            Text("Listening, ^[\(status.connections) connection](inflect: true)")
        case .listening:
            Text("Listening")
        case .unavailable(let reason):
            Text("Not listening: \(reason)")
                .foregroundStyle(.red)
        case .stopped:
            Text("Once running")
                .foregroundStyle(.secondary)
        }
    }
}
