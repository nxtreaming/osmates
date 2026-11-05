import OSMatesPresentation
import SwiftUI

// Sparkle's two settings and the beta channel (ADR-0083); a beta build's connection to osmates.com (ADR-0154).
struct UpdatesSettingsView: View {
    @Environment(SoftwareUpdater.self) private var updater
    @Environment(BetaModel.self) private var beta: BetaModel?

    var body: some View {
        Form {
            Section {
                Toggle(
                    "Check for updates automatically",
                    isOn: Binding(
                        get: { updater.automaticallyChecksForUpdates },
                        set: { updater.setAutomaticallyChecksForUpdates($0) })
                )
                .accessibilityIdentifier("settings.updates.automaticChecks")
                Toggle(
                    "Download and install updates automatically",
                    isOn: Binding(
                        get: { updater.automaticallyDownloadsUpdates },
                        set: { updater.setAutomaticallyDownloadsUpdates($0) })
                )
                .disabled(!updater.allowsAutomaticUpdates)
                .accessibilityIdentifier("settings.updates.automaticDownloads")
                Toggle(
                    isOn: Binding(
                        get: { updater.includesBetaVersions || updater.isBeta },
                        set: { updater.setIncludesBetaVersions($0) })
                ) {
                    Text("Include beta versions")
                    if updater.isBeta {
                        Text("This beta gets the betas that come after it.")
                            .foregroundStyle(.primary)
                    } else {
                        Text("Betas come before a release, to try what it changes.")
                            .foregroundStyle(.primary)
                    }
                }
                .disabled(updater.isBeta)
                .accessibilityIdentifier("settings.updates.betaVersions")
            }
            .disabled(!updater.isAvailable)
            if let beta {
                Section {
                    BetaConnectionView(model: beta, identifier: "settings.updates.beta")
                }
            }
            Section {
                LabeledContent("Last checked") {
                    if let date = updater.lastUpdateCheckDate {
                        Text(date, format: .dateTime).foregroundStyle(.primary)
                    } else {
                        Text("Never").foregroundStyle(.primary)
                    }
                }
                HStack {
                    Spacer()
                    Button("Check Now") { updater.checkForUpdates() }
                        .disabled(!updater.canCheckForUpdates)
                        .accessibilityIdentifier("settings.updates.checkNow")
                }
            }
            if !updater.isAvailable {
                Section {
                    Text(
                        "This build does not update itself. Updates come to the copy of OSMates downloaded from osmates.com."
                    )
                    .foregroundStyle(.primary)
                    .accessibilityIdentifier("settings.updates.unavailable")
                }
            } else if let failure = updater.startFailure {
                Section {
                    Text("Updates could not start: \(failure)")
                        .foregroundStyle(.primary)
                        .accessibilityIdentifier("settings.updates.startFailure")
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { updater.refresh() }
        .task { await beta?.refresh() }
    }
}
