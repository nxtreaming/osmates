import OSMatesPresentation
import SwiftUI

// The background service that runs the machines: what the app's window showed before the library.
struct GeneralSettingsView: View {
    @Environment(BackgroundService.self) private var background
    @Environment(LibraryModel.self) private var library

    var body: some View {
        Form {
            Section("Background Service") {
                LabeledContent("osmatesd", value: registration)
                if let status = library.status, background.isEnabled {
                    LabeledContent("Version", value: status.version)
                    LabeledContent("Process", value: String(status.processIdentifier))
                    LabeledContent(
                        "Shared Networks",
                        value: status.sharedNetworks.isEmpty
                            ? String(localized: "None") : status.sharedNetworks.formatted(.list(type: .and)))
                }
                HStack {
                    Spacer()
                    switch background.registration {
                    case .enabled:
                        Button("Unregister") { Task { await background.unregister() } }
                    case .requiresApproval:
                        Button("Open Login Items Settings") { background.openLoginItemsSettings() }
                    case .notRegistered, .notFound:
                        Button("Register") {
                            background.register()
                            Task { await library.load() }
                        }
                    }
                }
                if let failure = background.failure {
                    Label(failure, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red)
                }
            }
            Section {
                Text("Quitting OSMates stops no machine: the background service keeps them running.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear { background.refresh() }
    }

    private var registration: String {
        switch background.registration {
        case .enabled: String(localized: "Running")
        case .requiresApproval: String(localized: "Waiting for approval in Login Items")
        case .notRegistered: String(localized: "Not registered")
        case .notFound: String(localized: "Missing from the app")
        }
    }
}
