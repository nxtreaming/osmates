import OSMatesPresentation
import SwiftUI

public struct UpdatesSettingsView: View {
    @Environment(SoftwareUpdater.self) private var updater
    @Environment(BetaModel.self) private var beta: BetaModel?

    public init() {}

    public var body: some View {
        Form {
            Section {
                Toggle(
                    isOn: Binding(
                        get: { updater.automaticallyChecksForUpdates },
                        set: { updater.setAutomaticallyChecksForUpdates($0) })
                ) {
                    Text("Check for updates automatically", bundle: .module)
                }
                .accessibilityIdentifier("settings.updates.automaticChecks")
                Toggle(
                    isOn: Binding(
                        get: { updater.automaticallyDownloadsUpdates },
                        set: { updater.setAutomaticallyDownloadsUpdates($0) })
                ) {
                    Text("Download and install updates automatically", bundle: .module)
                }
                .disabled(!updater.allowsAutomaticUpdates)
                .accessibilityIdentifier("settings.updates.automaticDownloads")
                if beta == nil {
                    Toggle(
                        isOn: Binding(
                            get: { updater.includesBetaVersions || updater.isBeta },
                            set: { updater.setIncludesBetaVersions($0) })
                    ) {
                        Text("Include beta versions", bundle: .module)
                        Text("Betas come before a release, to try what it changes.", bundle: .module)
                            .foregroundStyle(.primary)
                    }
                    .disabled(updater.isBeta)
                    .accessibilityIdentifier("settings.updates.betaVersions")
                }
            }
            .disabled(!updater.isAvailable)
            if let beta {
                Section {
                    BetaConnectionView(model: beta, identifier: "settings.updates.beta")
                } header: {
                    Text("Beta Updates", bundle: .module)
                } footer: {
                    Text("This beta gets the betas that come after it.", bundle: .module)
                        .foregroundStyle(.primary)
                }
            }
            Section {
                LabeledContent {
                    Button {
                        updater.checkForUpdates()
                    } label: {
                        Text("Check Now", bundle: .module)
                    }
                    .disabled(!updater.canCheckForUpdates)
                    .accessibilityIdentifier("settings.updates.checkNow")
                } label: {
                    Text("Last checked", bundle: .module)
                    lastChecked
                        .foregroundStyle(.primary)
                        .accessibilityIdentifier("settings.updates.lastChecked")
                }
                if !updater.isAvailable {
                    Label {
                        Text(
                            "This build doesn’t update itself. Updates come to the copy of OSMates downloaded from osmates.com.",
                            bundle: .module)
                    } icon: {
                        Image(systemName: "info.circle")
                    }
                    .accessibilityIdentifier("settings.updates.unavailable")
                } else if let failure = updater.startFailure {
                    Warning(Text("Updates couldn’t start: \(failure)", bundle: .module))
                        .accessibilityIdentifier("settings.updates.startFailure")
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { updater.refresh() }
        .task { await beta?.refresh() }
    }

    private var lastChecked: Text {
        if let date = updater.lastUpdateCheckDate {
            Text(date, format: .dateTime)
        } else {
            Text("Never", bundle: .module)
        }
    }
}
