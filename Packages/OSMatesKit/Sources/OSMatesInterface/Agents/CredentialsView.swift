import AppKit
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// Adding, changing and granting need OSMates Pro; revoking and removing never do (ADR-0164 point 12).
public struct CredentialsView: View {
    @Environment(AccountModel.self) private var account: AccountModel?
    @Environment(\.openURL) private var openURL
    @Environment(\.openSettings) private var openSettings
    @Environment(SettingsNavigation.self) private var settings: SettingsNavigation?
    private let model: CredentialsModel
    private let machines: [(id: VirtualMachineID, name: String)]
    @State private var selection: CredentialsModel.Selection?
    @State private var sheet: CredentialSheet?
    @State private var removing: CredentialSummary?
    @State private var revokingEverywhere: CredentialSummary?

    public init(model: CredentialsModel, machines: [(id: VirtualMachineID, name: String)]) {
        self.model = model
        self.machines = machines
    }

    public var body: some View {
        content
            .toolbar { toolbar }
            .sheet(item: $sheet) { sheet in
                Group {
                    switch sheet.kind {
                    case .editor(let editor):
                        CredentialEditorView(model: model, editor: editor, perform: perform) { self.sheet = nil }
                    case .grant(let editor):
                        CredentialGrantView(model: model, editor: editor, machines: machines, perform: perform) {
                            self.sheet = nil
                        }
                    }
                }
                .presentationSizing(.fitted)
            }
            .alert(
                isPresented: Binding(get: { model.failure != nil }, set: { if !$0 { model.failure = nil } }),
                error: model.failure.map {
                    RecoverableFailure(
                        title: CredentialWords.failureTitle($0), error: $0.error,
                        performing: CredentialWords.performed
                    )
                }
            ) { failure in
                Button(String(localized: "OK", bundle: .module), role: .cancel) {}
                    .keyboardShortcut(.defaultAction)
                ForEach(failure.actions, id: \.self) { action in
                    Button(action.title()) { perform(action) }
                }
            } message: { failure in
                Text(verbatim: failure.recoverySuggestion ?? "")
            }
            .confirmationDialog(
                removing.map(CredentialWords.removeQuestion) ?? "",
                isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })
            ) {
                Button(String(localized: "Remove", bundle: .module), role: .destructive) {
                    if let credential = removing {
                        Task { await model.remove(credential.id) }
                    }
                }
                Button(String(localized: "Cancel", bundle: .module), role: .cancel) {}
            } message: {
                Text(verbatim: removing.map(CredentialWords.removeMessage) ?? "")
            }
            .confirmationDialog(
                revokingEverywhere.map(CredentialWords.revokeEverywhereQuestion) ?? "",
                isPresented: Binding(get: { revokingEverywhere != nil }, set: { if !$0 { revokingEverywhere = nil } })
            ) {
                Button(String(localized: "Revoke on Every Machine", bundle: .module), role: .destructive) {
                    if let credential = revokingEverywhere {
                        Task { await model.revokeEverywhere(credential.id) }
                    }
                }
                Button(String(localized: "Cancel", bundle: .module), role: .cancel) {}
            } message: {
                Text(verbatim: CredentialWords.revokeEverywhereMessage)
            }
            // A row removed elsewhere leaves nothing selected for the toolbar to act on.
            .onChange(of: model.credentials) {
                switch selection {
                case .credential(let id)? where model.credential(id) == nil: selection = nil
                case .grant? where model.row(selection) == nil: selection = nil
                default: break
                }
            }
    }

    // Off while the edition leaves credentials out; osmatesd's gate still decides (ADR-0164 point 18).
    private var requirement: EditionRequirement? {
        account?.requirement(for: .proxyCredentials, isOn: false)
    }

    private var listed: [CredentialSummary] {
        model.listed(matching: model.search)
    }

    private var machineName: String? {
        model.machine.map { id in
            machines.first { $0.id == id }?.name
                ?? model.credentials.flatMap(\.grants).first { $0.machineID == id }?.machine ?? id.description
        }
    }

    @ViewBuilder private var content: some View {
        if !model.isLoaded {
            if let problem = model.problem {
                ContentUnavailableView {
                    Label(LibraryWords.notRunning, systemImage: "exclamationmark.triangle")
                } description: {
                    Text(verbatim: Explanation(problem).description)
                } actions: {
                    Button(String(localized: "Try Again", bundle: .module)) { Task { await model.load() } }
                }
            } else {
                ProgressView(String(localized: "Loading Credentials", bundle: .module))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else if model.credentials.isEmpty, model.problem == nil {
            ContentUnavailableView {
                Label(String(localized: "No Credentials", bundle: .module), systemImage: "key")
            } description: {
                Text(
                    "Add a token or password for a service. A machine you grant it to holds only a placeholder.",
                    bundle: .module)
            } actions: {
                Button(String(localized: "Add Credential…", bundle: .module)) { add() }
                    .disabled(requirement != nil)
                    .accessibilityIdentifier("agents.credentials.addFirst")
                if let requirement {
                    EditionRequirementView(requirement, identifier: "agents.credentials")
                }
            }
        } else if listed.isEmpty, model.problem == nil {
            if let machineName, SearchQuery(model.search).isEmpty {
                ContentUnavailableView {
                    Label(CredentialWords.noneGranted(to: machineName), systemImage: "key")
                } description: {
                    Text(
                        "Show all machines, select a credential and click Grant… to give it to this one.",
                        bundle: .module)
                } actions: {
                    Button(String(localized: "Show All Machines", bundle: .module)) { model.machine = nil }
                }
            } else {
                ContentUnavailableView.search(text: model.search)
            }
        } else {
            list
        }
    }

    private var list: some View {
        List(selection: $selection) {
            if let problem = model.problem {
                Section {
                    ExplanationView(Explanation(problem))
                    Button(String(localized: "Try Again", bundle: .module)) { Task { await model.load() } }
                } header: {
                    Text("Credentials May Be Out of Date", bundle: .module)
                }
                .accessibilityIdentifier("agents.credentials.problem")
            }
            ForEach(listed, id: \.id) { credential in
                Section {
                    CredentialRow(credential: credential)
                        .tag(CredentialsModel.Selection.credential(credential.id))
                    ForEach(model.rows(of: credential)) { row in
                        CredentialGrantRow(row: row)
                            .tag(row.id)
                    }
                } header: {
                    Text(verbatim: credential.name)
                }
            }
            if let requirement {
                Section {
                    EditionRequirementView(requirement, identifier: "agents.credentials")
                }
            }
        }
        .contextMenu(forSelectionType: CredentialsModel.Selection.self) { items in
            menu(for: items.first)
        } primaryAction: { items in
            primary(items.first)
        }
        .accessibilityLabel(Text("Credentials", bundle: .module))
        .accessibilityIdentifier("agents.credentials")
    }

    @ViewBuilder private func menu(for selection: CredentialsModel.Selection?) -> some View {
        switch selection {
        case .grant(let id, let machine)?:
            Button(String(localized: "Grant Again…", bundle: .module)) { grant(id, machine: machine) }
                .disabled(requirement != nil)
            Button(String(localized: "Revoke", bundle: .module)) { Task { await model.revoke(id, on: machine) } }
            if let row = model.row(selection) {
                Button(String(localized: "Copy Placeholder", bundle: .module)) { copy(row.grant.placeholder) }
            }
            Divider()
            credentialActions(id)
        case .credential(let id)?:
            credentialActions(id)
        case nil:
            Button(String(localized: "Add Credential…", bundle: .module)) { add() }
                .disabled(requirement != nil)
        }
    }

    @ViewBuilder private func credentialActions(_ id: CredentialID) -> some View {
        Button(String(localized: "Change…", bundle: .module)) { change(id) }
            .disabled(requirement != nil)
            .accessibilityIdentifier("agents.credentials.change")
        Button(String(localized: "Grant to a Machine…", bundle: .module)) { grant(id) }
            .disabled(requirement != nil)
        Divider()
        Button(String(localized: "Revoke on Every Machine…", bundle: .module)) {
            revokingEverywhere = model.credential(id)
        }
        .disabled(model.credential(id)?.grants.isEmpty != false)
        .accessibilityIdentifier("agents.credentials.revokeEverywhere")
        Button(String(localized: "Remove…", bundle: .module)) { removing = model.credential(id) }
            .accessibilityIdentifier("agents.credentials.remove")
    }

    private func primary(_ selection: CredentialsModel.Selection?) {
        guard requirement == nil else { return }
        switch selection {
        case .grant(let id, let machine)?: grant(id, machine: machine)
        case .credential(let id)?: change(id)
        case nil: break
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            Button {
                add()
            } label: {
                Label(String(localized: "Add Credential…", bundle: .module), systemImage: "plus")
            }
            .disabled(requirement != nil)
            .help(String(localized: "Add a token or password, which stays in your Keychain", bundle: .module))
            .accessibilityIdentifier("agents.credentials.add")
            Button {
                if let selection { grant(selection.credential, machine: model.row(selection)?.grant.machineID) }
            } label: {
                Label(String(localized: "Grant…", bundle: .module), systemImage: "checkmark.circle")
            }
            .disabled(selection == nil || requirement != nil)
            .help(String(localized: "Grant the selected credential to a machine", bundle: .module))
            .accessibilityIdentifier("agents.credentials.grant")
            Button {
                if let row = model.row(selection) {
                    Task { await model.revoke(row.credential.id, on: row.grant.machineID) }
                }
            } label: {
                Label(String(localized: "Revoke", bundle: .module), systemImage: "minus.circle")
            }
            .disabled(model.row(selection) == nil)
            .help(String(localized: "Revoke the credential on the selected machine", bundle: .module))
            .accessibilityIdentifier("agents.credentials.revoke")
            Menu {
                if let selection {
                    credentialActions(selection.credential)
                }
            } label: {
                Label(String(localized: "Credential", bundle: .module), systemImage: "ellipsis.circle")
            }
            .disabled(selection == nil)
            .help(String(localized: "Change, revoke everywhere or remove the selected credential", bundle: .module))
            .accessibilityIdentifier("agents.credentials.menu")
        }
        ToolbarItem(placement: .primaryAction) {
            let filter = model.machineFilter(library: machines)
            MachineFilterPicker(
                filter, selection: Binding(get: { filter.choice(for: model.machine) }, set: { model.machine = $0.id }))
        }
    }

    private func add() {
        sheet = CredentialSheet(kind: .editor(CredentialEditor()))
    }

    private func change(_ id: CredentialID) {
        if let editor = model.editor(changing: id) {
            sheet = CredentialSheet(kind: .editor(editor))
        }
    }

    private func grant(_ id: CredentialID, machine: VirtualMachineID? = nil) {
        sheet = CredentialSheet(kind: .grant(model.grantEditor(credential: id, machine: machine)))
    }

    private func copy(_ placeholder: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(placeholder, forType: .string)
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

struct CredentialSheet: Identifiable {
    enum Kind {
        case editor(CredentialEditor)
        case grant(CredentialGrantEditor)
    }

    let id = UUID()
    let kind: Kind
}

private struct CredentialRow: View {
    let credential: CredentialSummary

    private var uses: [String] {
        credential.uses.map(CredentialWords.use)
    }

    private var notes: [String] {
        [credential.variable.map(CredentialWords.variable)].compactMap(\.self)
            + (credential.grants.isEmpty ? [CredentialWords.notGranted] : [])
    }

    private var lines: [String] {
        uses + notes
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(uses, id: \.self) { line in
                Text(verbatim: line)
            }
            ForEach(notes, id: \.self) { line in
                Text(verbatim: line)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(verbatim: credential.name))
        .accessibilityValue(Text(verbatim: lines.joined(separator: ", ")))
        .accessibilityIdentifier("agents.credentials.row")
    }
}

private struct CredentialGrantRow: View {
    let row: CredentialsModel.GrantRow

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Label {
                Text(verbatim: row.grant.machine)
            } icon: {
                Image(systemName: row.isActive ? "desktopcomputer" : "clock.badge.xmark")
                    .accessibilityHidden(true)
            }
            Spacer()
            Text(verbatim: CredentialWords.summary(of: row))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(verbatim: row.grant.machine))
        .accessibilityValue(Text(verbatim: CredentialWords.summary(of: row)))
        .accessibilityIdentifier("agents.credentials.grantRow")
    }
}
