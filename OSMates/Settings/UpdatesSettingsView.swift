import SwiftUI

// Sparkle's two settings and the beta channel (ADR-0083).
struct UpdatesSettingsView: View {
    @Environment(SoftwareUpdater.self) private var updater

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
                    isOn: Binding(get: { updater.includesBetaVersions }, set: { updater.setIncludesBetaVersions($0) })
                ) {
                    Text("Include beta versions")
                    Text("Betas come before a release, to try what it changes.")
                }
                .accessibilityIdentifier("settings.updates.betaVersions")
            }
            .disabled(!updater.isAvailable)
            Section {
                LabeledContent("Last checked") {
                    if let date = updater.lastUpdateCheckDate {
                        Text(date, format: .dateTime)
                    } else {
                        Text("Never")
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
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("settings.updates.unavailable")
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { updater.refresh() }
    }
}
