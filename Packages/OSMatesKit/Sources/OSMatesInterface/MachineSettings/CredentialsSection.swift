import AppKit
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// The authority's state is only the guest's claim (ADR-0160 point 7).
struct CredentialsSection: View {
    @Environment(AccountModel.self) private var account: AccountModel?
    @Environment(\.openURL) private var openURL
    @Environment(\.openSettings) private var openSettings
    @Environment(SettingsNavigation.self) private var settings: SettingsNavigation?
    let model: MachineSettingsModel
    let credentials: CredentialsModel
    let host: MachineSettingsHost
    @State private var grant: GrantSheet?

    var body: some View {
        Section {
            let rows = credentials.granted(on: model.machine)
            if rows.isEmpty {
                Text("No credential is granted to “\(model.name)”.", bundle: .module)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("settings.credentials.none")
            }
            ForEach(rows) { row in
                LabeledContent {
                    Button {
                        Task { await credentials.revoke(row.credential.id, on: model.machine) }
                    } label: {
                        Text("Revoke", bundle: .module)
                    }
                    .accessibilityLabel(Text("Revoke “\(row.credential.name)”", bundle: .module))
                    .accessibilityIdentifier("settings.credentials.revoke")
                } label: {
                    Text(verbatim: row.credential.name)
                    Text(verbatim: CredentialWords.summary(of: row))
                    Text(verbatim: CredentialWords.hosts(of: row.credential))
                }
                .contextMenu {
                    Button(String(localized: "Copy Placeholder", bundle: .module)) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(row.grant.placeholder, forType: .string)
                    }
                }
                .accessibilityIdentifier("settings.credentials.row")
            }
            if let trust {
                LabeledContent {
                    Text(verbatim: CredentialWords.trust(trust))
                } label: {
                    Text("Credential Authority", bundle: .module)
                }
                .accessibilityIdentifier("settings.credentials.trust")
            }
            Button {
                grant = GrantSheet(editor: credentials.grantEditor(machine: model.machine))
            } label: {
                Text("Grant a Credential…", bundle: .module)
            }
            .disabled(!credentials.isLoaded || credentials.credentials.isEmpty || requirement != nil)
            .accessibilityIdentifier("settings.credentials.grant")
            Button {
                host.showInLibrary(.credentials, model.machine)
            } label: {
                Text("Show Credentials", bundle: .module)
            }
            .accessibilityIdentifier("settings.credentials.show")
            trustButtons
            SettingProblem(credentials.problem)
        } header: {
            Text("Credentials", bundle: .module)
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text(
                    "Programs in “\(model.name)” hold a placeholder. OSMates puts the value in its place on requests to the credential’s hosts.",
                    bundle: .module
                )
                .foregroundStyle(.primary)
                if credentials.isLoaded, credentials.credentials.isEmpty {
                    Text("Add a credential in the library’s Credentials first.", bundle: .module)
                        .foregroundStyle(.primary)
                }
                if let requirement {
                    EditionRequirementView(requirement, identifier: "settings.credentials")
                }
            }
        }
        .sheet(item: $grant) { sheet in
            CredentialGrantView(
                model: credentials, editor: sheet.editor, machines: [(id: model.machine, name: model.name)],
                perform: perform
            ) {
                grant = nil
            }
            .presentationSizing(.fitted)
        }
        .alert(
            isPresented: Binding(get: { credentials.failure != nil }, set: { if !$0 { credentials.failure = nil } }),
            error: credentials.failure.map {
                RecoverableFailure(
                    title: CredentialWords.failureTitle($0), error: $0.error, performing: CredentialWords.performed)
            }
        ) { failure in
            Button(role: .cancel) {
            } label: {
                Text("OK", bundle: .module)
            }
            .keyboardShortcut(.defaultAction)
            ForEach(failure.actions, id: \.self) { action in
                Button(action.title()) { perform(action) }
            }
        } message: { failure in
            Text(verbatim: failure.recoverySuggestion ?? "")
        }
    }

    private var requirement: EditionRequirement? {
        account?.requirement(for: .proxyCredentials, isOn: false)
    }

    // The guest's answer here, else what the machine's agent last said in this run.
    private var trust: GuestTrustState? {
        credentials.trustAnswers[model.machine] ?? model.info?.agent?.trust
    }

    private var isRunning: Bool {
        model.info?.status.state == .running
    }

    // A macOS guest keeps the authority in a file until an administrator approves it.
    @ViewBuilder private var trustButtons: some View {
        let asking = credentials.trusting.contains(model.machine)
        let hasGrants = !credentials.granted(on: model.machine).isEmpty
        let removable = trust == .trusted || trust == .awaitingApproval
        if isRunning, (model.configuration?.operatingSystem == .macOS && hasGrants) || (!hasGrants && removable) {
            HStack {
                if model.configuration?.operatingSystem == .macOS, hasGrants {
                    Button {
                        Task { await credentials.trust(on: model.machine, named: model.name, remove: false) }
                    } label: {
                        Text("Ask an Administrator to Trust It…", bundle: .module)
                    }
                    .disabled(asking || trust == .trusted || requirement != nil)
                    .help(
                        String(
                            localized: "Someone at the machine’s screen approves it within 60 seconds", bundle: .module)
                    )
                    .accessibilityIdentifier("settings.credentials.askTrust")
                }
                if !hasGrants, removable {
                    Button {
                        Task { await credentials.trust(on: model.machine, named: model.name, remove: true) }
                    } label: {
                        Text("Remove the Authority", bundle: .module)
                    }
                    .disabled(asking)
                    .accessibilityIdentifier("settings.credentials.removeTrust")
                }
                if asking {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel(Text("Waiting for the machine", bundle: .module))
                }
            }
        }
    }

    private func perform(_ action: RecoveryAction) {
        switch action {
        case .openPage(let link): openURL(link.url)
        case .accountSettings: showAccount()
        default: break
        }
    }

    // Every window that shows this has the app's navigation; a view drawn alone opens Settings where it was.
    private func showAccount() {
        if let settings {
            settings.show(.account, with: openSettings)
        } else {
            openSettings()
        }
    }
}

private struct GrantSheet: Identifiable {
    let id = UUID()
    let editor: CredentialGrantEditor
}
