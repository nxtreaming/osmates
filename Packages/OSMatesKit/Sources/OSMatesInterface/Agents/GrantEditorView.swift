import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// Allow an Agent…, Edit… and a machine's Settings share it. No button takes Return, so Return never grants; Escape
// cancels. A failure stays in the sheet (ADR-0107 point 4, ADR-0155 point 11).
public struct GrantEditorView: View {
    public static let idealSize = CGSize(width: 520, height: 620)
    public static let minimumSize = CGSize(width: 460, height: 420)

    private let model: PermissionsModel
    // A machine's pane fixes the machine.
    private let fixedTarget: Bool
    // The folder Add Folder… chose, from the app's Open panel.
    private let chooseFolder: @MainActor () -> URL?
    // The executable's path Choose Program… chose, an app's own program for an app.
    private let chooseProgram: @MainActor () -> String?
    private let done: @MainActor () -> Void
    @State private var editor: GrantEditor
    @State private var isSaving = false

    public init(
        model: PermissionsModel, editor: GrantEditor, fixedTarget: Bool,
        chooseFolder: @escaping @MainActor () -> URL?, chooseProgram: @escaping @MainActor () -> String? = { nil },
        done: @escaping @MainActor () -> Void
    ) {
        self.model = model
        self.fixedTarget = fixedTarget
        self.chooseFolder = chooseFolder
        self.chooseProgram = chooseProgram
        self.done = done
        _editor = State(initialValue: editor)
    }

    // The Agent picker's items: an agent, a program chosen by its path, and Choose Program…, which opens a panel and
    // keeps what was chosen before when it is cancelled.
    private enum AgentChoice: Hashable {
        case agent(GrantEditor.Agent?)
        case chooseProgram
    }

    public var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    clientPicker
                    targetPicker
                } header: {
                    Text(verbatim: title)
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)
                } footer: {
                    if editor.picksClient {
                        Text(
                            "Choose Program… allows a program that hasn’t asked yet. OSMates reads its signature when you allow it.",
                            bundle: .module)
                    }
                }
                Section {
                    ScopeToggles(
                        offered: editor.offeredScopes, administrator: nil,
                        scopes: Binding(
                            get: { editor.values.scopes },
                            set: { scopes in
                                for scope in editor.offeredScopes {
                                    editor.set(scope, scopes.contains(scope))
                                }
                            }),
                        lasting: editor.isMixed ? editor.lasting : [:])
                } header: {
                    Text("What It May Do", bundle: .module)
                } footer: {
                    if editor.target == .newMachines {
                        Text("On new machines it may only create, clone and run throwaway machines.", bundle: .module)
                    }
                }
                if editor.values.scopes.contains(.hostTransfer) {
                    folders
                }
                duration
            }
            .formStyle(.grouped)
            Divider()
            // Under the form and above the buttons, so it shows however far the form scrolled.
            if let problem = editor.problem {
                ExplanationView(AgentWords.editorProblem(problem, client: editor.client, target: targetName))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding([.horizontal, .top])
                    .accessibilityIdentifier("grant.problem")
            }
            HStack {
                Spacer()
                Button(String(localized: "Cancel", bundle: .module), role: .cancel) { done() }
                    .keyboardShortcut(.cancelAction)
                Button(saveTitle, role: editor.revokes ? .destructive : nil) { save() }
                    .disabled(!editor.canSave || isSaving)
                    .accessibilityIdentifier("grant.save")
            }
            .padding()
        }
        .frame(
            minWidth: Self.minimumSize.width, idealWidth: Self.idealSize.width, maxWidth: .infinity,
            minHeight: Self.minimumSize.height, idealHeight: Self.idealSize.height, maxHeight: .infinity
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("grant.sheet")
        .onChange(of: editor.agent) { editor = model.loaded(editor) }
        .onChange(of: editor.target) { editor = model.loaded(editor) }
    }

    private var title: String {
        editor.picksClient || editor.isNew
            ? String(localized: "Allow an Agent", bundle: .module)
            : String(localized: "Edit What the Agent May Do", bundle: .module)
    }

    private var saveTitle: String {
        if editor.revokes { return String(localized: "Revoke", bundle: .module) }
        return editor.isNew ? String(localized: "Allow", bundle: .module) : String(localized: "Save", bundle: .module)
    }

    private var targetName: String {
        editor.target.map { AgentWords.target($0, names: model.permissions.machineNames) } ?? ""
    }

    @ViewBuilder private var clientPicker: some View {
        if editor.picksClient {
            Picker(String(localized: "Agent", bundle: .module), selection: agentChoice) {
                Text("Choose…", bundle: .module).tag(AgentChoice.agent(nil))
                ForEach(model.editableClients, id: \.client.key) { known in
                    Text(verbatim: AgentWords.name(known.client)).tag(AgentChoice.agent(.known(known.client)))
                }
                if let program = editor.program {
                    Text(verbatim: AgentWords.macPath(program)).tag(AgentChoice.agent(.program(program)))
                }
                Divider()
                Text("Choose Program…", bundle: .module).tag(AgentChoice.chooseProgram)
            }
            .accessibilityIdentifier("grant.client")
        } else if let client = editor.client {
            ReadableRow(Text("Agent", bundle: .module)) {
                Text(verbatim: AgentWords.name(client))
            }
        }
    }

    private var agentChoice: Binding<AgentChoice> {
        Binding {
            .agent(editor.agent)
        } set: { choice in
            switch choice {
            case .agent(let agent):
                editor.agent = agent
            // After the menu closes, so the panel is not opened from within the picker's own event.
            case .chooseProgram:
                Task { @MainActor in
                    if let path = chooseProgram() {
                        editor.program = path
                    }
                }
            }
        }
    }

    @ViewBuilder private var targetPicker: some View {
        if fixedTarget || !editor.picksClient, editor.target != nil {
            ReadableRow(Text("Machine", bundle: .module)) {
                Text(verbatim: targetName)
            }
        } else {
            Picker(String(localized: "Machine", bundle: .module), selection: $editor.target) {
                Text("Choose…", bundle: .module).tag(PermissionTarget?.none)
                ForEach(model.machines, id: \.id) { machine in
                    Text(verbatim: machine.name).tag(PermissionTarget?.some(.machine(machine.id)))
                }
                Text("New Machines", bundle: .module).tag(PermissionTarget?.some(.newMachines))
            }
            .accessibilityIdentifier("grant.target")
        }
    }

    // Rows by their folder's path, which the editor keeps once.
    private var folders: some View {
        Section {
            ForEach(editor.values.folders, id: \.path) { folder in
                LabeledContent {
                    HStack {
                        Toggle(
                            isOn: Binding(
                                get: { editor.values.folders.first { $0.path == folder.path }?.readOnly ?? true },
                                set: { editor.setReadOnly($0, folder: folder.path) })
                        ) {
                            Text("Read Only", bundle: .module)
                        }
                        .accessibilityLabel(Text("Read Only, \(AgentWords.macPath(folder.path))", bundle: .module))
                        Button {
                            editor.remove(folder: folder.path)
                        } label: {
                            Label(String(localized: "Remove", bundle: .module), systemImage: "minus.circle")
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .accessibilityLabel(Text("Remove \(AgentWords.macPath(folder.path))", bundle: .module))
                    }
                } label: {
                    Text(verbatim: AgentWords.macPath(folder.path))
                        .textSelection(.enabled)
                }
            }
            Button(String(localized: "Add Folder…", bundle: .module)) {
                if let url = chooseFolder() {
                    editor.add(folder: url.path(percentEncoded: false))
                }
            }
            .accessibilityIdentifier("grant.addFolder")
        } header: {
            Text("Folders Whose Copies Don’t Ask", bundle: .module)
        } footer: {
            if editor.refolds, editor.copiesDuration == .day {
                Text("Copies with these folders last 24 hours from when you save.", bundle: .module)
            }
        }
    }

    private var duration: some View {
        Section {
            Picker(String(localized: "Duration", bundle: .module), selection: $editor.values.duration) {
                ForEach(editor.durations, id: \.self) { duration in
                    Text(verbatim: AgentWords.duration(duration)).tag(duration)
                }
            }
            .accessibilityIdentifier("grant.duration")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                if editor.isMixed {
                    Text("For what you tick now. What it may do already keeps its own time.", bundle: .module)
                } else {
                    Text("24 Hours counts from now. A session that runs keeps only what is ticked.", bundle: .module)
                }
                if editor.sessionOnly {
                    Text(
                        "What it may do here lasts for its session; Save keeps it for the time chosen.",
                        bundle: .module)
                }
                if let kind = editor.client?.kind, let limit = AgentWords.limit(kind) {
                    Text(verbatim: limit)
                }
            }
        }
    }

    private func save() {
        isSaving = true
        Task {
            var saving = editor
            let saved = await model.save(&saving)
            editor = saving
            isSaving = false
            if saved {
                done()
            }
        }
    }
}
