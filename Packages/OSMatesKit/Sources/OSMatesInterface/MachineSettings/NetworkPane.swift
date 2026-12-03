import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// The Mac's NAT, or a shared or host-only network machines join by name; the MAC address stays (ADR-0010, ADR-0148).
struct NetworkPane: View {
    let model: MachineSettingsModel
    @State private var newNetwork: NetworkSpec.Mode?

    var body: some View {
        Form {
            Section {
                Picker(
                    selection: Binding(
                        get: { model.network.network?.mode },
                        set: { mode in Task { await model.setNetwork(mode.map(model.network(for:)) ?? .nat) } })
                ) {
                    Text("Shared with the Mac", bundle: .module).tag(NetworkSpec.Mode?.none)
                    Text("Shared Network", bundle: .module).tag(NetworkSpec.Mode?.some(.shared))
                    Text("Host-Only Network", bundle: .module).tag(NetworkSpec.Mode?.some(.hostOnly))
                } label: {
                    Text(MachineSettingsItem.connection.title)
                }
                .pickerStyle(.radioGroup)
                .accessibilityIdentifier("settings.network")
                .settingsItem(.connection)
                if let network = model.network.network {
                    LabeledContent {
                        HStack {
                            Picker(
                                selection: Binding(
                                    get: { network.name },
                                    set: { name in
                                        Task { await model.setNetwork(NetworkChoice(network.mode, name: name)) }
                                    })
                            ) {
                                ForEach(model.knownNetworks(network.mode), id: \.self) { name in
                                    Text(verbatim: name).tag(name)
                                }
                            } label: {
                                Text("Name", bundle: .module)
                            }
                            .labelsHidden()
                            .accessibilityIdentifier("settings.network.name")
                            Button {
                                newNetwork = network.mode
                            } label: {
                                Text("New Network…", bundle: .module)
                            }
                            .accessibilityIdentifier("settings.network.new")
                        }
                    } label: {
                        Text("Name", bundle: .module)
                    }
                    .settingsItem(member: .connection)
                }
                SettingProblem(model.error(of: .network))
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: MachineSettingsWords.reach(of: model.network.network?.mode))
                    if model.network.network != nil {
                        Text(verbatim: MachineSettingsWords.namedNetworkRestarts)
                    }
                    if let waits = MachineSettingsWords.networkWaits(model) {
                        Text(verbatim: waits)
                            .accessibilityIdentifier("settings.networkWaits")
                    }
                }
                .foregroundStyle(.primary)
            }
            .disabled(!model.isHardwareEditable)
            NetworkAccessSection(model: model)
            Section {
                if let address = model.configuration?.network?.macAddress {
                    LabeledContent {
                        Text(verbatim: address.description)
                            .foregroundStyle(.primary)
                            .textSelection(.enabled)
                    } label: {
                        Text("MAC Address", bundle: .module)
                    }
                }
                LabeledContent {
                    if let addresses = model.info?.agent?.guest?.addresses, !addresses.isEmpty {
                        Text(verbatim: addresses.map(\.address).joined(separator: ", "))
                            .foregroundStyle(.primary)
                            .textSelection(.enabled)
                    } else if model.isRunning {
                        Text("None yet", bundle: .module)
                            .foregroundStyle(.primary)
                    } else {
                        Text("Shown while it runs", bundle: .module)
                            .foregroundStyle(.primary)
                    }
                } label: {
                    Text("Addresses", bundle: .module)
                }
                .accessibilityIdentifier("settings.addresses")
            } header: {
                Text(MachineSettingsItem.identity.title)
            }
            .settingsItem(.identity)
            // Forwards change through the command line and agents, which ask the person for each (ADR-0084).
            Section {
                if model.forwards.isEmpty {
                    Text("None", bundle: .module)
                }
                ForEach(model.forwards, id: \.forward.key) { status in
                    LabeledContent {
                        ForwardState(status: status)
                    } label: {
                        Text(verbatim: MachineSettingsWords.forwardFrom(status.forward))
                        Text(verbatim: MachineSettingsWords.forwardTo(status.forward))
                    }
                    .textSelection(.enabled)
                }
            } header: {
                Text(MachineSettingsItem.portForwards.title)
            } footer: {
                Text("Only this Mac reaches them. Add forwards with the osmates command.", bundle: .module)
                    .foregroundStyle(.primary)
            }
            .settingsItem(.portForwards)
        }
        .formStyle(.grouped)
        .sheet(isPresented: Binding(get: { newNetwork != nil }, set: { if !$0 { newNetwork = nil } })) {
            if let newNetwork {
                NewNetworkSheet(model: model, mode: newNetwork)
            }
        }
    }
}

private struct ForwardState: View {
    let status: ForwardStatus

    var body: some View {
        if case .unavailable = status.state {
            Label {
                Text(verbatim: MachineSettingsWords.forwardState(status))
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill")
                    .symbolRenderingMode(.multicolor)
                    .accessibilityHidden(true)
            }
        } else {
            Text(verbatim: MachineSettingsWords.forwardState(status))
                .foregroundStyle(.primary)
        }
    }
}

// A name for a network of the kind picked, which osmatesd makes at the machine's next start; a blank or unusable
// name says why and leaves the sheet open.
struct NewNetworkSheet: View {
    let model: MachineSettingsModel
    let mode: NetworkSpec.Mode
    @State var text = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let check = model.checkNetworkName(text, mode: mode)
        Form {
            Section {
                TextField(text: $text) {
                    Text("Name", bundle: .module)
                }
                .accessibilityIdentifier("settings.network.newName")
                .onSubmit { create(check) }
                if case .taken(let mode) = check {
                    Label {
                        Text(verbatim: MachineSettingsWords.networkNameTaken(by: mode))
                    } icon: {
                        Image(systemName: "xmark.octagon.fill")
                            .symbolRenderingMode(.multicolor)
                            .accessibilityHidden(true)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("settings.network.newNameProblem")
                }
            } header: {
                Text(verbatim: MachineSettingsWords.newNetwork(mode))
            } footer: {
                Text(verbatim: MachineSettingsWords.reach(of: mode))
                    .foregroundStyle(.primary)
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 320, idealWidth: 380)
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
                    create(check)
                } label: {
                    Text("Create", bundle: .module)
                }
                .disabled(!check.isName)
            }
        }
    }

    private func create(_ check: MachineSettingsModel.NetworkNameCheck) {
        guard case .name(let name) = check else { return }
        dismiss()
        Task { await model.setNetwork(NetworkChoice(mode, name: name)) }
    }
}

extension MachineSettingsModel.NetworkNameCheck {
    var isName: Bool {
        if case .name = self { true } else { false }
    }
}
