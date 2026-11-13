import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// What this Mac runs, why, how long its year of updates covers it, and what Free and Pro hold; no badge, countdown or
// nag (ADR-0164 point 18). The account's sign-in comes with the official app's private package.
public struct AccountSettingsView: View {
    @Environment(AccountModel.self) private var account
    private let licenseAgreement: URL

    // `licenseAgreement`: the official app's terms on osmates.com.
    public init(licenseAgreement: URL) {
        self.licenseAgreement = licenseAgreement
    }

    public var body: some View {
        Group {
            switch account.reading {
            case .reading:
                ProgressView()
                    .accessibilityLabel(Text("Reading This Mac’s Edition", bundle: .module))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .failed(let reason):
                ContentUnavailableView {
                    Label {
                        Text("Edition Unavailable", bundle: .module)
                    } icon: {
                        Image(systemName: "person.crop.circle.badge.exclamationmark")
                    }
                } description: {
                    Text(verbatim: reason)
                } actions: {
                    Button {
                        Task { await account.refresh() }
                    } label: {
                        Text("Try Again", bundle: .module)
                    }
                    .accessibilityIdentifier("settings.account.tryAgain")
                }
                .accessibilityIdentifier("settings.account.unavailable")
            case .read(let entitlement):
                form(entitlement)
            }
        }
        .task { await account.refresh() }
    }

    private func form(_ entitlement: Entitlement) -> some View {
        Form {
            Section {
                LabeledContent {
                    Text(verbatim: EditionWords.edition(entitlement.edition))
                        .accessibilityIdentifier("settings.account.edition")
                } label: {
                    Text("Edition", bundle: .module)
                    Text(verbatim: EditionWords.standing(entitlement))
                        .foregroundStyle(.primary)
                        .accessibilityIdentifier("settings.account.standing")
                }
                LabeledContent {
                    Text(verbatim: EditionWords.machinesAtOnce(entitlement))
                        .accessibilityIdentifier("settings.account.machines")
                } label: {
                    Text("Machines at once", bundle: .module)
                }
            }
            if entitlement.updatesThrough != nil || entitlement.validThrough != nil {
                coverage(entitlement)
            }
            Section {
                ForEach(account.features, id: \.feature) { row in
                    LabeledContent {
                        included(row.isIncluded)
                    } label: {
                        Text(verbatim: EditionWords.feature(row.feature))
                    }
                    .accessibilityIdentifier("settings.account.feature.\(row.feature.rawValue)")
                }
            } header: {
                Text("What Pro and Team Add", bundle: .module)
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(
                        "OSMates Free runs every system with snapshots, clones, shares, networks and the egress allowlist. Agents get the command line, MCP and every tool. Team gives Pro to each named seat.",
                        bundle: .module
                    )
                    .foregroundStyle(.primary)
                    .accessibilityIdentifier("settings.account.free")
                    ButtonRow {
                        Link(destination: OSMatesLink.plans.url) {
                            Text(verbatim: RecoveryAction.openPage(.plans).title())
                        }
                        .accessibilityIdentifier("settings.account.plans")
                        // The agreement covers only a build with the private package, which decides by its account.
                        if entitlement.basis == .account {
                            Link(destination: licenseAgreement) {
                                Text("License Agreement", bundle: .module)
                            }
                            .accessibilityIdentifier("settings.account.licenseAgreement")
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private func coverage(_ entitlement: Entitlement) -> some View {
        Section {
            if let through = entitlement.updatesThrough {
                LabeledContent {
                    Text(verbatim: EditionWords.day(through))
                        .accessibilityIdentifier("settings.account.updatesThrough")
                } label: {
                    Text("Pro updates through", bundle: .module)
                    Text(
                        "Pro stays, for good, on every release dated on or before this day. A later release runs as Free unless you renew.",
                        bundle: .module
                    )
                    .foregroundStyle(.primary)
                }
            }
            if let valid = entitlement.validThrough {
                LabeledContent {
                    Text(verbatim: EditionWords.day(valid))
                        .accessibilityIdentifier("settings.account.validThrough")
                } label: {
                    Text("Confirmed through", bundle: .module)
                    Text("OSMates confirms the account again before then while the Mac is online.", bundle: .module)
                        .foregroundStyle(.primary)
                }
            }
        } header: {
            Text("Coverage", bundle: .module)
        }
    }

    private func included(_ isIncluded: Bool) -> some View {
        Label {
            isIncluded ? Text("Included", bundle: .module) : Text("Not included", bundle: .module)
        } icon: {
            Image(systemName: isIncluded ? "checkmark.circle" : "minus.circle")
                .accessibilityHidden(true)
        }
    }
}
