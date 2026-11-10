import OSMatesDomain
import OSMatesPresentation
import SwiftUI

public struct UpdatesSettingsView: View {
    @Environment(SoftwareUpdater.self) private var updater
    @Environment(BetaModel.self) private var beta: BetaModel?
    @Environment(AccountModel.self) private var account: AccountModel?
    @State private var asksToInstall = false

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
            if let uncovered = updater.uncovered, case .through(let end) = updater.coverage {
                renewal(uncovered, end: end)
            }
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
        .task { await account?.refresh() }
    }

    // Sparkle offers no release past Pro's year of updates; this says one exists, what renewing costs when the account
    // says, and Install Anyway takes it as Free (ADR-0164 point 19).
    private func renewal(_ release: UncoveredRelease, end: Date) -> some View {
        Section {
            Label {
                Text(
                    "OSMates \(release.version) came out after this Mac’s Pro updates ended on \(end, format: .dateTime.day().month().year()).",
                    bundle: .module
                )
                .accessibilityIdentifier("settings.updates.uncovered")
            } icon: {
                Image(systemName: "info.circle")
            }
            if let price = account?.entitlement?.renewalPrice {
                Text(
                    "Renew Pro’s updates for \(price.amount, format: .currency(code: price.currency)) to get it with Pro. Installed without renewing, it runs as OSMates Free. This version keeps Pro.",
                    bundle: .module
                )
                .accessibilityIdentifier("settings.updates.renewalPrice")
            } else {
                Text(
                    "Renew Pro’s updates to get it with Pro. Installed without renewing, it runs as OSMates Free. This version keeps Pro.",
                    bundle: .module)
            }
            ButtonRow {
                Link(destination: OSMatesLink.plans.url) {
                    Text(verbatim: RecoveryAction.openPage(.plans).title())
                }
                .accessibilityIdentifier("settings.updates.plans")
                Button {
                    asksToInstall = true
                } label: {
                    Text("Install Anyway…", bundle: .module)
                }
                .disabled(!updater.canCheckForUpdates)
                .accessibilityIdentifier("settings.updates.installAnyway")
            }
        } header: {
            Text("Newer Release", bundle: .module)
        }
        .confirmationDialog(
            Text("Install OSMates \(release.version) anyway?", bundle: .module), isPresented: $asksToInstall
        ) {
            Button {
                updater.installAnyway()
            } label: {
                Text("Install Anyway", bundle: .module)
            }
            Button(role: .cancel) {
            } label: {
                Text("Cancel", bundle: .module)
            }
        } message: {
            Text(
                "It runs as OSMates Free: two machines at once and none of Pro’s features. Machines and their settings stay, and renewing Pro’s updates turns Pro on again.",
                bundle: .module)
        }
    }

    private var lastChecked: Text {
        if let date = updater.lastUpdateCheckDate {
            Text(date, format: .dateTime)
        } else {
            Text("Never", bundle: .module)
        }
    }
}
