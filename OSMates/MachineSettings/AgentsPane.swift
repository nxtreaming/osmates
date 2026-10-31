import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// The agents that may use the machine, its creator's access, whether programs in it may ask for its snapshots,
// reverts and restarts, and whether agents' sessions are recorded (ADR-0107 point 6, ADR-0131, ADR-0101).
struct AgentsPane: View {
    let model: MachineSettingsModel
    @Environment(WindowRequests.self) private var requests
    @Environment(\.openWindow) private var openWindow
    @State private var editing: EditorItem?

    var body: some View {
        Form {
            if let agents = model.agents {
                Section {
                    let rows = agents.rows(on: model.machine)
                    let creator = agents.creator(of: model.machine)
                    if rows.isEmpty, creator == nil {
                        Text("No agent may use this machine yet. The first time one asks, OSMates asks you.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(rows) { row in
                        LabeledContent {
                            HStack {
                                Text(AgentText.row(row))
                                    .foregroundStyle(.secondary)
                                Button("Edit…") { edit(row, in: agents) }
                                Button("Revoke") {
                                    Task { await agents.revoke(client: row.client, target: row.target) }
                                }
                            }
                        } label: {
                            Text(agents.client(row.client).map(AgentText.name) ?? row.client)
                        }
                        .accessibilityIdentifier("settings.agents.row")
                    }
                    if let creator {
                        LabeledContent(agents.client(creator.client).map(AgentText.name) ?? creator.client) {
                            Text(AgentText.creator(creator, names: agents.permissions.machineNames))
                                .foregroundStyle(.secondary)
                        }
                        .accessibilityIdentifier("settings.agents.creator")
                    }
                    Button("Allow an Agent…") {
                        editing = EditorItem(editor: agents.editor(target: .machine(model.machine)))
                    }
                    .accessibilityIdentifier("settings.agents.allow")
                } header: {
                    Text("Agents That May Use It")
                }
            }
            if model.agents != nil, model.offersGuestRequests {
                Section {
                    Toggle(
                        "Programs in \(model.name) can take snapshots, revert and restart it",
                        isOn: Binding(
                            get: { model.guestRequests },
                            set: { allowed in Task { await model.setGuestRequests(allowed) } })
                    )
                    .accessibilityIdentifier("settings.agents.guest")
                } header: {
                    Text("Programs in This Machine")
                } footer: {
                    Text(
                        "Root and administrators in \(model.name) run osmates-agent host, and so can agents allowed to run programs as an administrator in \(model.name). A revert saves \(model.name) first as its snapshot policy says."
                    )
                    .foregroundStyle(.secondary)
                }
            }
            Section {
                Picker(
                    "Record Agent Sessions",
                    selection: Binding(
                        get: { model.recording },
                        set: { setting in Task { await model.setRecording(setting) } })
                ) {
                    Text("Off").tag(RecordingSetting.off)
                    Text("Screens and Output").tag(RecordingSetting.on)
                    Text("Screens, Output and Video").tag(RecordingSetting.video)
                }
                .accessibilityIdentifier("settings.recording")
                .disabled(model.configuration == nil)
                ErrorText(error: model.error(of: .recording))
                Button("Show Recordings") {
                    requests.requestAgents(.recordings, machine: model.machine)
                    openWindow(id: AgentsWindow.id)
                }
                .disabled(!model.hasRecordings)
                .accessibilityIdentifier("settings.showRecordings")
            } footer: {
                Text(
                    "OSMates keeps what agents see and do on this machine for 14 days, outside Time Machine: the screenshots they take, the screen after each of their steps, their programs’ output and, with video, the display without sound. OSMates takes screens and video of its own only while an agent holds the machine, never while you have it. Agents can’t read recordings through OSMates; programs that run as you, an agent’s shell included, can."
                )
                .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .task {
            await model.refreshRecordings()
            await model.agents?.load()
        }
        .sheet(item: $editing) { item in
            if let agents = model.agents {
                GrantEditorSheet(model: agents, fixedTarget: true, editor: item.editor)
            }
        }
        .alert(
            isPresented: Binding(
                get: { model.agents?.failure != nil }, set: { if !$0 { model.agents?.failure = nil } }),
            error: model.agents?.failure.map {
                RecoverableFailure(
                    title: String(localized: "What the agent may do did not change"), error: $0.error, performing: [])
            }
        ) { _ in
            Button("OK", role: .cancel) {}
                .keyboardShortcut(.defaultAction)
        } message: { failure in
            Text(failure.recoverySuggestion ?? "")
        }
    }

    private func edit(_ row: PermissionsModel.TargetRow, in agents: PermissionsModel) {
        guard let client = agents.client(row.client) else { return }
        editing = EditorItem(editor: agents.editor(for: client, target: row.target))
    }
}
