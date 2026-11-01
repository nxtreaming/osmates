import AppKit
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// No default button, so Return never grants (ADR-0107 point 4).
struct GrantEditorSheet: View {
    let model: PermissionsModel
    // A machine's pane fixes the machine.
    let fixedTarget: Bool
    @State var editor: GrantEditor
    @State private var isSaving = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title)
                .font(.headline)
            Form {
                clientPicker
                targetPicker
                Section("It may") {
                    ScopeToggles(
                        offered: editor.offeredScopes, administrator: nil,
                        scopes: Binding(
                            get: { editor.values.scopes },
                            set: { scopes in
                                for scope in editor.offeredScopes {
                                    editor.set(scope, scopes.contains(scope))
                                }
                            }))
                    if editor.target == .newMachines {
                        Text("On new machines it may only create, clone and run throwaway machines.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                if editor.values.scopes.contains(.hostTransfer) {
                    folders
                }
                Section {
                    Picker("Duration", selection: $editor.values.duration) {
                        ForEach(editor.durations, id: \.self) { duration in
                            Text(AgentText.duration(duration)).tag(duration)
                        }
                    }
                    .accessibilityIdentifier("grant.duration")
                    if let kind = editor.client?.kind, let limit = AgentText.limit(kind) {
                        Text(limit)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } footer: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("24 Hours counts from now. A session that runs keeps only what is ticked.")
                        if editor.sessionOnly {
                            Text("What it may do here lasts for its session; Save keeps it for the time chosen.")
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(saveTitle, role: editor.revokes ? .destructive : nil) {
                    isSaving = true
                    Task {
                        if await model.save(editor) {
                            dismiss()
                        }
                        isSaving = false
                    }
                }
                .disabled(!editor.canSave || isSaving)
                .accessibilityIdentifier("grant.save")
            }
        }
        .padding(20)
        .frame(width: 520, height: 600)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("grant.sheet")
        .onChange(of: editor.client) { editor = model.loaded(editor) }
        .onChange(of: editor.target) { editor = model.loaded(editor) }
    }

    private var title: String {
        editor.picksClient ? String(localized: "Allow an Agent") : String(localized: "Edit What the Agent May Do")
    }

    private var saveTitle: String {
        if editor.revokes { return String(localized: "Revoke") }
        return editor.isNew ? String(localized: "Allow") : String(localized: "Save")
    }

    @ViewBuilder
    private var clientPicker: some View {
        Section {
            if editor.picksClient {
                Picker("Agent", selection: $editor.client) {
                    Text("Choose…").tag(GrantEditor.Client?.none)
                    ForEach(model.permissions.clients, id: \.client.key) { known in
                        Text(AgentText.name(known.client)).tag(GrantEditor.Client?.some(.known(known.client)))
                    }
                    if case .program(let path) = editor.client {
                        Text(AgentText.macPath(path)).tag(GrantEditor.Client?.some(.program(path)))
                    }
                }
                .accessibilityIdentifier("grant.client")
                Button("Choose Program…") { chooseProgram() }
                    .accessibilityIdentifier("grant.chooseProgram")
            } else if case .known(let client) = editor.client {
                LabeledContent("Agent", value: AgentText.name(client))
            }
        } footer: {
            if editor.picksClient {
                Text(
                    "An app may run OSMates through a helper that OSMates knows by its own signature. Such an agent is best allowed by picking it here once it has asked."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var targetPicker: some View {
        Section {
            if fixedTarget || !editor.picksClient, let target = editor.target {
                LabeledContent("Machine", value: AgentText.target(target, names: model.permissions.machineNames))
            } else {
                Picker("Machine", selection: $editor.target) {
                    Text("Choose…").tag(PermissionTarget?.none)
                    ForEach(machines, id: \.id) { machine in
                        Text(machine.name).tag(PermissionTarget?.some(.machine(machine.id)))
                    }
                    Text("New Machines").tag(PermissionTarget?.some(.newMachines))
                }
                .accessibilityIdentifier("grant.target")
            }
        }
    }

    private var machines: [(id: VirtualMachineID, name: String)] {
        model.permissions.machineNames.map { ($0.key, $0.value) }.sorted { $0.name < $1.name }
    }

    private var folders: some View {
        Section("Folders Whose Copies Don’t Ask") {
            ForEach(Array(editor.values.folders.enumerated()), id: \.offset) { index, folder in
                HStack {
                    Text(AgentText.macPath(folder.path))
                    Spacer()
                    Toggle("Read Only", isOn: $editor.values.folders[index].readOnly)
                    Button("Remove", systemImage: "minus.circle") { editor.values.folders.remove(at: index) }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                }
            }
            Button("Add Folder…") { addFolder() }
        }
    }

    // An app's own program, or any executable; osmatesd reads its signature.
    private func chooseProgram() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.treatsFilePackagesAsDirectories = false
        panel.message = String(localized: "Choose the program that runs OSMates’ MCP server.")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let program =
            url.pathExtension == "app" ? Bundle(url: url)?.executableURL ?? url : url
        editor.client = .program(program.resolvingSymlinksInPath().path(percentEncoded: false))
    }

    private func addFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let folder = FolderAllowance(path: url.path(percentEncoded: false), readOnly: true)
        if !editor.values.folders.contains(where: { $0.path == folder.path }) {
            editor.values.folders.append(folder)
        }
    }
}
