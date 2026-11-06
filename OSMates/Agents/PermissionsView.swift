import OSMatesApplication
import OSMatesDomain
import OSMatesPlatform
import OSMatesPresentation
import SwiftUI

// Clients by signature, their grants by target and the machines they made (ADR-0107 points 3 to 5).
struct PermissionsView: View {
    @Environment(PermissionsModel.self) private var model
    @Environment(LibraryNavigation.self) private var navigation
    @State private var selection: String?
    @State private var editing: EditorItem?
    @State private var revokingAll: AgentClient?

    var body: some View {
        Group {
            if let problem = model.problem, !model.isLoaded {
                DaemonUnavailableView(problem: problem) { await model.load() }
            } else if model.isLoaded, model.groups.isEmpty, model.questions.isEmpty {
                ContentUnavailableView(
                    "No Agent Has Used OSMates", systemImage: "person.badge.key",
                    description: Text(
                        "The first time an agent uses a machine, OSMates asks you. Allow one ahead with Allow an Agent…."
                    ))
            } else if model.isLoaded, questions.isEmpty, groups.isEmpty {
                ContentUnavailableView.search(text: navigation.destinationSearch)
            } else {
                list
            }
        }
        .toolbar { toolbar }
        .inspector(isPresented: Bindable(navigation).isInspectorShown) {
            ClientInspector(client: selectedClient)
                .inspectorColumnWidth(min: 240, ideal: 300, max: 420)
        }
        .sheet(item: $editing) { item in
            GrantEditorSheet(model: model, fixedTarget: false, editor: item.editor)
        }
        .alert(
            isPresented: Binding(get: { model.failure != nil }, set: { if !$0 { model.failure = nil } }),
            error: model.failure.map { RecoverableFailure(title: title(of: $0), error: $0.error, performing: []) }
        ) { _ in
            Button("OK", role: .cancel) {}
                .keyboardShortcut(.defaultAction)
        } message: { failure in
            Text(failure.recoverySuggestion ?? "")
        }
        .confirmationDialog(
            revokingAll.map { String(localized: "Revoke everything \(AgentText.name($0)) may do?") } ?? "",
            isPresented: Binding(get: { revokingAll != nil }, set: { if !$0 { revokingAll = nil } })
        ) {
            Button("Revoke Everything", role: .destructive) {
                if let client = revokingAll {
                    Task { await model.revokeAll(client: client.key) }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("It may do nothing on any machine until you allow it again. A session that runs asks first.")
        }
        .task { await model.load() }
    }

    private var questions: [ApprovalRequest] {
        model.questions(matching: navigation.destinationSearch)
    }

    private var groups: [PermissionsModel.ClientGroup] {
        model.groups(matching: navigation.destinationSearch)
    }

    private var list: some View {
        List(selection: $selection) {
            if !questions.isEmpty {
                Section("Waiting for You") {
                    ForEach(questions) { question in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(AgentText.name(question.client))
                                Text(AgentText.summary(question.subject))
                                    .font(.caption)
                            }
                            Spacer()
                            Button("Answer…") { AppLinkOpener.open(question.id.url, in: Bundle.main.bundleURL) }
                                .accessibilityIdentifier("agents.permissions.answer")
                        }
                        .tag("question:\(question.id)")
                    }
                }
            }
            ForEach(groups) { group in
                Section {
                    if group.targets.isEmpty, group.created.isEmpty {
                        Text("Nothing allowed")
                    }
                    ForEach(group.targets) { row in
                        LabeledContent(AgentText.target(row.target, names: model.permissions.machineNames)) {
                            Text(AgentText.row(row))
                                .foregroundStyle(.primary)
                        }
                        .tag(row.id)
                        .contextMenu {
                            Button("Edit…") { edit(row) }
                            Button("Revoke") { Task { await model.revoke(client: row.client, target: row.target) } }
                        }
                        .accessibilityIdentifier("agents.permissions.row")
                    }
                    ForEach(group.created, id: \.machine) { made in
                        CreatorRow(made: made, names: model.permissions.machineNames) { target in
                            selection = "\(made.client)|\(target)"
                        }
                        .tag("creator:\(made.machine)")
                    }
                } header: {
                    HStack {
                        Text(AgentText.name(group.known.client))
                        Spacer()
                        Menu {
                            Button("Allow on Another Machine…") {
                                editing = EditorItem(editor: model.editor(for: group.known.client))
                            }
                            Button("Revoke Everything…") { revokingAll = group.known.client }
                        } label: {
                            Label("Actions", systemImage: "ellipsis.circle")
                                .labelStyle(.iconOnly)
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                        .accessibilityLabel(Text("Actions for \(AgentText.name(group.known.client))"))
                        .accessibilityIdentifier("agents.permissions.actions")
                    }
                    // Named, so that VoiceOver says whose section the Actions menu is in.
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel(Text(AgentText.name(group.known.client)))
                }
            }
        }
        .accessibilityLabel("Permissions")
        .accessibilityIdentifier("agents.permissions")
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            Button("Allow an Agent…", systemImage: "plus") { editing = EditorItem(editor: model.editor()) }
                .help("Allow an agent’s program to use a machine before it asks")
                .accessibilityIdentifier("agents.permissions.allow")
            Button("Edit…", systemImage: "slider.horizontal.3") {
                if let row = selectedRow { edit(row) }
            }
            .disabled(selectedRow == nil)
            .accessibilityIdentifier("agents.permissions.edit")
            Button("Revoke", systemImage: "minus.circle") {
                if let row = selectedRow {
                    Task { await model.revoke(client: row.client, target: row.target) }
                }
            }
            .disabled(selectedRow == nil)
            .accessibilityIdentifier("agents.permissions.revoke")
            Button("Show Inspector", systemImage: "sidebar.trailing") { navigation.isInspectorShown.toggle() }
        }
    }

    private var selectedRow: PermissionsModel.TargetRow? {
        groups.flatMap(\.targets).first { $0.id == selection }
    }

    private var selectedClient: KnownClient? {
        guard let selection else { return nil }
        let key = selection.split(separator: "|").first.map(String.init) ?? selection
        return groups.first { $0.known.client.key == key }?.known
            ?? groups.first { $0.created.contains { "creator:\($0.machine)" == selection } }?.known
    }

    private func edit(_ row: PermissionsModel.TargetRow) {
        guard let client = model.client(row.client) else { return }
        editing = EditorItem(editor: model.editor(for: client, target: row.target))
    }

    private func title(of failure: PermissionsModel.Failure) -> String {
        switch failure.action {
        case .save: String(localized: "What the agent may do did not change")
        case .revoke: String(localized: "The permission was not revoked")
        case .profile: String(localized: "The agent's profile did not change")
        }
    }
}

// A sheet's item: the editor as it opened.
struct EditorItem: Identifiable {
    let id = UUID()
    let editor: GrantEditor
}

// What making a machine gives its creator, shown without Edit or Revoke: no grant takes it away.
struct CreatorRow: View {
    let made: CreatorAccess
    let names: [VirtualMachineID: String]
    let show: (PermissionTarget) -> Void

    var body: some View {
        LabeledContent(AgentText.target(.machine(made.machine), names: names)) {
            HStack {
                Text(AgentText.creator(made, names: names))
                    .foregroundStyle(.primary)
                if let origin = made.origin {
                    Button("Show \(names[origin] ?? origin.description)") { show(.machine(origin)) }
                        .buttonStyle(.link)
                } else {
                    Button("Show New Machines") { show(.newMachines) }
                        .buttonStyle(.link)
                }
            }
        }
        .accessibilityIdentifier("agents.permissions.creator")
    }
}
