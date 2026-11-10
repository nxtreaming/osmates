import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// What Permissions asks of the app: the Agent Question window at a question, and the Open panels of Add Folder… and
// Choose Program….
public struct PermissionsHost {
    public var answer: @MainActor (WaitingQuestion) -> Void
    public var chooseFolder: @MainActor () -> URL?
    public var chooseProgram: @MainActor () -> String?

    public init(
        answer: @escaping @MainActor (WaitingQuestion) -> Void = { _ in },
        chooseFolder: @escaping @MainActor () -> URL? = { nil },
        chooseProgram: @escaping @MainActor () -> String? = { nil }
    ) {
        self.answer = answer
        self.chooseFolder = chooseFolder
        self.chooseProgram = chooseProgram
    }
}

// The questions that wait, then each agent with what it may do on each machine and the machines it made; the inspector
// says who the selected row's agent is (ADR-0107 points 3 to 5, ADR-0155 point 11). Every action of a row is in its
// context menu and the toolbar.
public struct PermissionsView: View {
    private let model: PermissionsModel
    private let questions: [WaitingQuestion]
    private let machines: MachineFilter
    private let host: PermissionsHost
    @Binding private var search: String
    @Binding private var isInspectorShown: Bool
    @State private var selection: PermissionsModel.Selection?
    @State private var editing: EditorItem?
    @State private var revokingAll: AgentClient?

    public init(
        model: PermissionsModel, questions: [WaitingQuestion], search: Binding<String>, machines: MachineFilter,
        isInspectorShown: Binding<Bool>, host: PermissionsHost
    ) {
        self.model = model
        self.questions = questions
        self.machines = machines
        self.host = host
        _search = search
        _isInspectorShown = isInspectorShown
    }

    public var body: some View {
        content
            .toolbar { toolbar }
            .inspector(isPresented: $isInspectorShown) {
                let known = model.known(of: selection, among: questions)
                PermissionsInspector(
                    client: model.agent(of: selection, among: questions), known: known,
                    setProfile: { profile in
                        if let key = known?.client.key {
                            Task { await model.setProfile(profile, of: key) }
                        }
                    }
                )
                .inspectorColumnWidth(min: 240, ideal: 300, max: 420)
            }
            .sheet(item: $editing) { item in
                GrantEditorView(
                    model: model, editor: item.editor, fixedTarget: false, chooseFolder: host.chooseFolder,
                    chooseProgram: host.chooseProgram, done: { editing = nil }
                )
                .presentationSizing(.fitted)
            }
            .alert(
                isPresented: Binding(get: { model.failure != nil }, set: { if !$0 { model.failure = nil } }),
                error: model.failure.map {
                    RecoverableFailure(title: AgentWords.failureTitle($0.action), error: $0.error, performing: [])
                }
            ) { _ in
                Button(String(localized: "OK", bundle: .module), role: .cancel) {}
                    .keyboardShortcut(.defaultAction)
            } message: { failure in
                Text(verbatim: failure.recoverySuggestion ?? "")
            }
            .confirmationDialog(
                revokingAll.map(AgentWords.revokeEverythingQuestion) ?? "",
                isPresented: Binding(get: { revokingAll != nil }, set: { if !$0 { revokingAll = nil } })
            ) {
                Button(String(localized: "Revoke Everything", bundle: .module), role: .destructive) {
                    if let client = revokingAll {
                        Task { await model.revokeAll(client: client.key) }
                    }
                }
                Button(String(localized: "Cancel", bundle: .module), role: .cancel) {}
            } message: {
                Text(verbatim: AgentWords.revokeEverythingMessage)
            }
    }

    private var waiting: [WaitingQuestion] {
        model.waiting(questions, matching: search)
    }

    private var groups: [PermissionsModel.ClientGroup] {
        model.groups(matching: search)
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
                ProgressView(String(localized: "Loading Permissions", bundle: .module))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else if model.permissions.clients.isEmpty, questions.isEmpty, model.problem == nil {
            ContentUnavailableView {
                Label(String(localized: "No Agent Has Asked Yet", bundle: .module), systemImage: "person.badge.key")
            } description: {
                Text("When an agent first uses a machine, OSMates asks you here.", bundle: .module)
            } actions: {
                Button(String(localized: "Allow an Agent…", bundle: .module)) { allow() }
            }
        } else if waiting.isEmpty, groups.isEmpty, model.problem == nil {
            if let machine = model.machine, SearchQuery(search).isEmpty {
                ContentUnavailableView {
                    Label(
                        String(
                            localized: "No Agent May Use \(AgentWords.target(.machine(machine), names: names))",
                            bundle: .module),
                        systemImage: "person.badge.key")
                } description: {
                    Text("The first time one asks, OSMates asks you.", bundle: .module)
                } actions: {
                    Button(String(localized: "Show All Machines", bundle: .module)) { model.machine = nil }
                }
            } else {
                ContentUnavailableView.search(text: search)
            }
        } else {
            list
        }
    }

    private var names: [VirtualMachineID: String] {
        model.permissions.machineNames
    }

    private var list: some View {
        List(selection: $selection) {
            if let problem = model.problem {
                Section {
                    ExplanationView(Explanation(problem))
                    Button(String(localized: "Try Again", bundle: .module)) { Task { await model.load() } }
                } header: {
                    Text("Permissions May Be Out of Date", bundle: .module)
                }
                .accessibilityIdentifier("agents.permissions.problem")
            }
            if !waiting.isEmpty {
                Section {
                    ForEach(waiting) { question in
                        QuestionRow(question: question) { host.answer(question) }
                            .tag(PermissionsModel.Selection.question(question.id))
                    }
                } header: {
                    Text("Waiting for You", bundle: .module)
                }
            }
            ForEach(groups) { group in
                Section {
                    if group.targets.isEmpty, group.created.isEmpty {
                        Text("Nothing allowed", bundle: .module)
                            .tag(PermissionsModel.Selection.agent(group.id))
                    }
                    ForEach(group.targets) { row in
                        Group {
                            if row.hasGrants {
                                GrantRow(row: row, names: names)
                            } else {
                                SourceRow(row: row, agent: group.known.client, names: names) { edit(row) }
                            }
                        }
                        .tag(PermissionsModel.Selection.grant(client: row.client, target: row.target))
                    }
                    ForEach(group.created, id: \.machine) { made in
                        CreatorRow(
                            made: made, agent: group.known.client, names: names,
                            show: model.selection(sourceOf: made) == nil ? nil : { reveal(made) }
                        )
                        .tag(PermissionsModel.Selection.creator(made.machine))
                    }
                } header: {
                    Text(verbatim: AgentWords.name(group.known.client))
                }
            }
        }
        .contextMenu(forSelectionType: PermissionsModel.Selection.self) { items in
            menu(for: items.first)
        } primaryAction: { items in
            primary(items.first)
        }
        .accessibilityLabel(Text("Permissions", bundle: .module))
        .accessibilityIdentifier("agents.permissions")
    }

    @ViewBuilder private func menu(for selection: PermissionsModel.Selection?) -> some View {
        switch selection {
        case .question(let id)?:
            if let question = questions.first(where: { $0.id == id }) {
                Button(String(localized: "Answer…", bundle: .module)) { host.answer(question) }
            }
        case .grant?:
            if let row = model.row(selection), row.hasGrants {
                Button(String(localized: "Edit…", bundle: .module)) { edit(row) }
                Button(String(localized: "Revoke", bundle: .module)) { revoke(row) }
            } else if let row = model.row(selection) {
                Button(String(localized: "Allow…", bundle: .module)) { edit(row) }
            }
        case .creator(let machine)?:
            if let made = model.creator(of: machine), model.selection(sourceOf: made) != nil {
                Button(AgentWords.showSource(of: made, names: names)) { reveal(made) }
            }
        case .agent?:
            EmptyView()
        case nil:
            Button(String(localized: "Allow an Agent…", bundle: .module)) { allow() }
        }
        if let agent = agentToAct(on: selection) {
            Divider()
            agentActions(agent)
        }
    }

    @ViewBuilder private func agentActions(_ agent: AgentClient) -> some View {
        Button(AgentWords.allowOnAnotherMachine()) { editing = EditorItem(editor: model.editor(for: agent)) }
            .disabled(!model.editableClients.contains { $0.client.key == agent.key })
            .accessibilityIdentifier("agents.permissions.allowElsewhere")
        Button(AgentWords.revokeEverything(for: agent)) { revokingAll = agent }
            .accessibilityIdentifier("agents.permissions.revokeEverything")
    }

    private func primary(_ selection: PermissionsModel.Selection?) {
        switch selection {
        case .question(let id)?:
            if let question = questions.first(where: { $0.id == id }) { host.answer(question) }
        case .grant?:
            if let row = model.row(selection) { edit(row) }
        case .creator(let machine)?:
            if let made = model.creator(of: machine) { reveal(made) }
        case .agent?, nil:
            break
        }
    }

    // A paired Mac's agent is that Mac's to allow.
    private func agentToAct(on selection: PermissionsModel.Selection?) -> AgentClient? {
        guard model.known(of: selection, among: questions) != nil else { return nil }
        return model.agent(of: selection, among: questions)
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            Button {
                allow()
            } label: {
                Label(String(localized: "Allow an Agent…", bundle: .module), systemImage: "plus")
            }
            .help(String(localized: "Allow an agent’s program to use a machine before it asks", bundle: .module))
            .accessibilityIdentifier("agents.permissions.allow")
            Button {
                if let row = model.row(selection) { edit(row) }
            } label: {
                Label(String(localized: "Edit…", bundle: .module), systemImage: "slider.horizontal.3")
            }
            .disabled(model.row(selection) == nil)
            .help(String(localized: "Change what the agent may do on the machine", bundle: .module))
            .accessibilityIdentifier("agents.permissions.edit")
            Button {
                if let row = model.row(selection) { revoke(row) }
            } label: {
                Label(String(localized: "Revoke", bundle: .module), systemImage: "minus.circle")
            }
            .disabled(model.row(selection)?.hasGrants != true)
            .help(String(localized: "Take back what the agent may do on the machine", bundle: .module))
            .accessibilityIdentifier("agents.permissions.revoke")
            Menu {
                if let agent = agentToAct(on: selection) {
                    agentActions(agent)
                }
            } label: {
                Label(String(localized: "Agent", bundle: .module), systemImage: "person.crop.circle")
            }
            .disabled(agentToAct(on: selection) == nil)
            .help(
                String(
                    localized: "Allow the selected row’s agent elsewhere, or revoke everything it may do",
                    bundle: .module)
            )
            .accessibilityIdentifier("agents.permissions.agent")
        }
        ToolbarItem(placement: .primaryAction) {
            MachineFilterPicker(
                machines,
                selection: Binding(get: { machines.choice(for: model.machine) }, set: { model.machine = $0.id }))
        }
    }

    private func allow() {
        editing = EditorItem(editor: model.editor())
    }

    private func edit(_ row: PermissionsModel.TargetRow) {
        guard let client = model.client(row.client) else { return }
        editing = EditorItem(editor: model.editor(for: client, target: row.target))
    }

    private func revoke(_ row: PermissionsModel.TargetRow) {
        Task { await model.revoke(client: row.client, target: row.target) }
    }

    private func reveal(_ made: CreatorAccess) {
        var text = search
        guard let source = model.reveal(sourceOf: made, search: &text) else { return }
        selection = source
        search = text
    }
}

// A sheet's item: the editor as it opened.
struct EditorItem: Identifiable {
    let id = UUID()
    let editor: GrantEditor
}

private struct QuestionRow: View {
    let question: WaitingQuestion
    let answer: () -> Void

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: AgentWords.name(question.question.client))
                Text(verbatim: AgentWords.summary(question.question.subject))
                    .foregroundStyle(.secondary)
                if let mac = question.macName {
                    Text(verbatim: AgentWords.onMac(mac))
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            Button(String(localized: "Answer…", bundle: .module), action: answer)
                .accessibilityLabel(
                    Text(verbatim: AgentWords.answer(question.question.subject, client: question.question.client))
                )
                .accessibilityIdentifier("agents.permissions.answer")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("agents.permissions.question")
    }
}

// A target, what the agent may do there, until when, and the Access Limit when it is below Full.
private struct GrantRow: View {
    let row: PermissionsModel.TargetRow
    let names: [VirtualMachineID: String]

    private var value: String {
        [
            AgentWords.scopes(row.scopes, on: row.target), row.limit.map(AgentWords.limited(by:)),
            AgentWords.lasting(row),
        ]
        .compactMap(\.self).filter { !$0.isEmpty }.joined(separator: ", ")
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: AgentWords.target(row.target, names: names))
                Text(verbatim: AgentWords.scopes(row.scopes, on: row.target))
                    .foregroundStyle(.secondary)
                if let limit = row.limit {
                    Text(verbatim: AgentWords.limited(by: limit))
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("agents.permissions.limited")
                }
            }
            Spacer()
            Text(verbatim: AgentWords.lasting(row))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(verbatim: AgentWords.target(row.target, names: names)))
        .accessibilityValue(Text(verbatim: value))
        .accessibilityIdentifier("agents.permissions.row")
    }
}

// Where a machine the agent made gets its access, with no grant left there.
private struct SourceRow: View {
    let row: PermissionsModel.TargetRow
    let agent: AgentClient
    let names: [VirtualMachineID: String]
    let allow: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: AgentWords.target(row.target, names: names))
                Text(verbatim: AgentWords.scopes(row.scopes, on: row.target))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button(String(localized: "Allow…", bundle: .module), action: allow)
                .accessibilityLabel(Text(verbatim: AgentWords.allow(agent, on: row.target, names: names)))
                .accessibilityIdentifier("agents.permissions.allowSource")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("agents.permissions.unallowed")
    }
}

// What making a machine gives its creator, without Edit or Revoke: no grant takes it away, so it changes at its source.
// A clone of a machine that is gone has no source to show.
private struct CreatorRow: View {
    let made: CreatorAccess
    let agent: AgentClient
    let names: [VirtualMachineID: String]
    let show: (() -> Void)?

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: AgentWords.target(.machine(made.machine), names: names))
                Text(verbatim: AgentWords.creator(made, by: agent, names: names))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            if let show {
                Button(AgentWords.showSource(of: made, names: names), action: show)
                    .buttonStyle(.link)
                    .accessibilityIdentifier("agents.permissions.source")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("agents.permissions.creator")
    }
}
