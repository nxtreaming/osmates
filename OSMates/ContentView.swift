import SwiftUI

struct ContentView: View {
    @Environment(ServiceModel.self) private var model

    var body: some View {
        Form {
            Section("Background service") {
                LabeledContent("osmatesd", value: model.registration.description)
                if let status = model.status {
                    LabeledContent("Version", value: status.version)
                    LabeledContent("Process", value: String(status.processIdentifier))
                    LabeledContent(
                        "Shared networks",
                        value: status.sharedNetworks.isEmpty
                            ? "None" : status.sharedNetworks.formatted(.list(type: .and))
                    )
                }
                registrationButton
            }
            Section("Virtual machines") {
                if model.virtualMachines.isEmpty {
                    Text("No virtual machines.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(model.virtualMachines) { machine in
                        LabeledContent(machine.name, value: machine.state.rawValue)
                    }
                }
            }
            if let error = model.lastError {
                Section {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red)
                }
            }
        }
        .formStyle(.grouped)
        .task { await model.monitor() }
    }

    @ViewBuilder private var registrationButton: some View {
        switch model.registration {
        case .enabled:
            Button("Unregister") { Task { await model.unregister() } }
        case .requiresApproval:
            Button("Open Login Items Settings") { model.openLoginItemsSettings() }
        case .notRegistered, .notFound:
            Button("Register") { model.register() }
        }
    }
}
