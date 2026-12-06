import OSMatesDomain
import OSMatesPresentation
import SwiftUI

public struct UpdatesSettingsView: View {
    @Environment(SoftwareUpdater.self) private var updater
    @Environment(AccountModel.self) private var account: AccountModel?
    @State private var asksToInstall = false

    public init() {}

    public var body: some View {
        Form {
            status
            Section {
                Toggle(
                    isOn: Binding(
                        get: { updater.automaticallyChecksForUpdates },
                        set: { updater.setAutomaticallyChecksForUpdates($0) })
                ) {
                    Text(SettingsItem.automaticChecks.title)
                }
                .accessibilityIdentifier("settings.updates.automaticChecks")
                .settingsItem(.automaticChecks)
                Toggle(
                    isOn: Binding(
                        get: { updater.automaticallyDownloadsUpdates },
                        set: { updater.setAutomaticallyDownloadsUpdates($0) })
                ) {
                    Text(SettingsItem.automaticDownloads.title)
                }
                .disabled(!updater.allowsAutomaticUpdates)
                .accessibilityIdentifier("settings.updates.automaticDownloads")
                .settingsItem(.automaticDownloads)
                Toggle(
                    isOn: Binding(
                        get: { updater.includesBetaVersions }, set: { updater.setIncludesBetaVersions($0) })
                ) {
                    Text(SettingsItem.betaVersions.title)
                    Text("Betas come before a release, to try what it changes.", bundle: .module)
                        .foregroundStyle(.primary)
                }
                .accessibilityIdentifier("settings.updates.betaVersions")
                .settingsItem(.betaVersions)
            }
            .disabled(!updater.isAvailable)
            if let uncovered = updater.uncovered, let lapse = updater.coverage.lapse(released: uncovered.released) {
                newerRelease(uncovered, lapse: lapse)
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
            .settingsItem(.checkNow)
        }
        .formStyle(.grouped)
        .onAppear { updater.refresh() }
        .task { await account?.refresh() }
    }

    // The running version, and the release the Update item offers (ADR-0240).
    private var status: some View {
        Section {
            LabeledContent {
                if updater.available != nil {
                    Button {
                        updater.checkForUpdates()
                    } label: {
                        Text("Update…", bundle: .module)
                    }
                    .buttonStyle(.glassProminent)
                    .disabled(!updater.canCheckForUpdates)
                    .accessibilityIdentifier("settings.updates.update")
                } else {
                    Text(verbatim: UpdateWords.version(of: .main))
                }
            } label: {
                if let release = updater.available {
                    Text(verbatim: UpdateWords.available(release))
                    Text("You have \(UpdateWords.version(of: .main)).", bundle: .module)
                        .foregroundStyle(.primary)
                } else {
                    Text(SettingsItem.version.title)
                }
            }
            .accessibilityIdentifier("settings.updates.status")
            .settingsItem(.version)
        }
    }

    // Sparkle offers no release outside Pro's years of updates; Install Anyway takes one as Free (ADR-0164 point 19).
    private func newerRelease(_ release: UncoveredRelease, lapse: EditionLapse) -> some View {
        let yearEnded: Bool = if case .releaseAfterUpdates = lapse { true } else { false }
        return Section {
            Label {
                uncovered(release, lapse)
                    .accessibilityIdentifier("settings.updates.uncovered")
            } icon: {
                Image(systemName: "info.circle")
            }
            if !yearEnded {
                Text(
                    "Installed, it runs as OSMates Free, and renewing doesn’t change that. This version keeps Pro.",
                    bundle: .module)
            } else {
                Text("Installed, it runs as OSMates Free. This version keeps Pro.", bundle: .module)
                renewal
            }
            ButtonRow {
                if yearEnded {
                    Link(destination: OSMatesLink.plans.url) {
                        Text(verbatim: RecoveryAction.openPage(.plans).title())
                    }
                    .accessibilityIdentifier("settings.updates.plans")
                }
                Button {
                    asksToInstall = true
                } label: {
                    Text("Install Anyway…", bundle: .module)
                }
                .disabled(!updater.canCheckForUpdates)
                .accessibilityIdentifier("settings.updates.installAnyway")
            }
        } header: {
            Text(SettingsItem.newerRelease.title)
        }
        .settingsItem(.newerRelease)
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
            if yearEnded {
                Text(
                    "It runs as OSMates Free, without Pro’s features. Machines and their settings stay. A renewal gives Pro to releases dated from the day you pay.",
                    bundle: .module)
            } else {
                Text(
                    "It runs as OSMates Free, without Pro’s features. Machines and their settings stay, and a later release dated within the current year of updates runs as Pro.",
                    bundle: .module)
            }
        }
    }

    private func uncovered(_ release: UncoveredRelease, _ lapse: EditionLapse) -> Text {
        switch lapse {
        case .releaseBetweenUpdates(let ended, let renewed):
            Text(
                "OSMates \(release.version) came out between the end of this Mac’s Pro updates on \(ended, format: .dateTime.day().month().year()) and their renewal on \(renewed, format: .dateTime.day().month().year()).",
                bundle: .module)
        case .releaseBeforeListedUpdates(let from):
            Text(
                "OSMates \(release.version) came out before the oldest year of Pro updates this Mac’s account lists, from \(from, format: .dateTime.day().month().year()).",
                bundle: .module)
        case .releaseAfterUpdates(let end):
            Text(
                "OSMates \(release.version) came out after this Mac’s year of Pro updates ended on \(end, format: .dateTime.day().month().year()).",
                bundle: .module)
        case .ended, .unconfirmed, .unreadable, .macLimit, .removedFromAccount, .accountLocked:
            Text(verbatim: release.version)
        }
    }

    // A sentence of its own: a renewal never gives Pro to the release listed above (ADR-0164 point 19).
    @ViewBuilder private var renewal: some View {
        if let price = account?.entitlement?.renewalPrice {
            Text(
                "A renewal costs \(price.amount, format: .currency(code: price.currency)) and gives Pro to releases dated from the day you pay.",
                bundle: .module
            )
            .accessibilityIdentifier("settings.updates.renewalPrice")
        } else {
            Text("A renewal gives Pro to releases dated from the day you pay.", bundle: .module)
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
