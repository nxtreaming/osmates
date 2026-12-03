import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// Whether agents' sessions are recorded, whether programs in the machine may ask for its snapshots, reverts and
// restarts, the way to the library's Permissions and Recordings for it, and the credentials granted to it (ADR-0101,
// ADR-0107 points 6 and 17, ADR-0131, ADR-0155, ADR-0160).
struct AgentsPane: View {
    let model: MachineSettingsModel
    let host: MachineSettingsHost

    var body: some View {
        Form {
            Section {
                Picker(
                    selection: Binding(
                        get: { model.recording },
                        set: { setting in Task { await model.setRecording(setting) } })
                ) {
                    Text("Off", bundle: .module).tag(RecordingSetting.off)
                    Text("Screens and Output", bundle: .module).tag(RecordingSetting.on)
                    Text("Screens, Output and Video", bundle: .module).tag(RecordingSetting.video)
                    Text("Trajectory", bundle: .module).tag(RecordingSetting.trajectory)
                } label: {
                    Text(MachineSettingsItem.recording.title)
                }
                .accessibilityIdentifier("settings.recording")
                .disabled(model.configuration == nil)
                .settingsItem(.recording)
                SettingProblem(model.error(of: .recording))
                LabeledContent {
                    Button {
                        host.showInLibrary(.recordings, model.machine)
                    } label: {
                        Text("Show Recordings", bundle: .module)
                    }
                    .disabled(model.recordingsProblem != nil)
                    .accessibilityIdentifier("settings.showRecordings")
                } label: {
                    Text("Recordings", bundle: .module)
                    if let count = MachineSettingsWords.recordings(model.recordingCount) {
                        Text(verbatim: count)
                    }
                }
                .settingsItem(member: .recording)
                if let problem = model.recordingsProblem {
                    Label {
                        Text(verbatim: MachineSettingsWords.recordingsProblem(problem, of: model.name))
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .symbolRenderingMode(.multicolor)
                            .accessibilityHidden(true)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("settings.recordingsProblem")
                }
            } footer: {
                Text(
                    "OSMates keeps what agents see and do on this machine for 14 days, outside Time Machine: the screenshots they take, the screen after each of their steps, their programs’ output, the machine’s network log and, with video, the display without sound. With Trajectory, also every input the agent sends, its typed and pasted text included, and a tree after each step. OSMates takes screens and video of its own only while an agent holds the machine, never while you have it. Agents can’t read recordings through OSMates; programs that run as you, an agent’s shell included, can.",
                    bundle: .module
                )
                .foregroundStyle(.primary)
            }
            if model.offersGuestRequests, let agents = model.agents {
                Section {
                    Toggle(
                        isOn: Binding(
                            get: { model.guestRequests },
                            set: { allowed in Task { await model.setGuestRequests(allowed) } })
                    ) {
                        Text(MachineSettingsItem.guestRequests.title)
                    }
                    .disabled(!agents.isLoaded)
                    .accessibilityIdentifier("settings.agents.guest")
                    .settingsItem(.guestRequests)
                    SettingProblem(agents.problem)
                } footer: {
                    Text(
                        "Root and administrators in “\(model.name)” run osmates-agent host, and so can agents allowed to run programs as an administrator in it. A revert saves “\(model.name)” first as its snapshot policy says.",
                        bundle: .module
                    )
                    .foregroundStyle(.primary)
                }
            }
            Section {
                Button {
                    host.allowAgent(model.machine)
                } label: {
                    Text("Allow an Agent…", bundle: .module)
                }
                .disabled(model.agents == nil)
                .accessibilityIdentifier("settings.agents.allow")
                Button {
                    host.showInLibrary(.permissions, model.machine)
                } label: {
                    Text("Show Permissions for This Machine", bundle: .module)
                }
                .accessibilityIdentifier("settings.agents.showPermissions")
            } header: {
                Text(MachineSettingsItem.permissions.title)
            } footer: {
                Text(
                    "Which agents may use “\(model.name)”, and what each may do, are in the library’s Permissions.",
                    bundle: .module
                )
                .foregroundStyle(.primary)
            }
            .settingsItem(.permissions)
            // Only a library machine holds grants, and a template never changes (ADR-0160 point 4, ADR-0161).
            if let credentials = model.credentials, let configuration = model.configuration, !configuration.isTemplate {
                CredentialsSection(model: model, credentials: credentials, host: host)
            }
        }
        .formStyle(.grouped)
        .task {
            await model.refreshRecordings()
            await model.agents?.load()
            await model.credentials?.load()
        }
        .alert(
            Text("What the agent may do did not change.", bundle: .module),
            isPresented: Binding(
                get: { model.agents?.failure != nil }, set: { if !$0 { model.agents?.failure = nil } }),
            presenting: model.agents?.failure
        ) { _ in
            Button(role: .cancel) {
            } label: {
                Text("OK", bundle: .module)
            }
            .keyboardShortcut(.defaultAction)
        } message: { failure in
            Text(verbatim: Explanation(failure.error).description)
        }
    }
}
