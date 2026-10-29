import AppKit
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// Whether agents' sessions on the machine are recorded, applied at once (ADR-0079 point 8, ADR-0101).
struct RecordingPane: View {
    let model: MachineSettingsModel

    var body: some View {
        Form {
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
                ErrorText(error: model.error(of: .recording))
            } footer: {
                Text(
                    "OSMates keeps what agents see and do on this machine for 14 days, outside Time Machine: the screenshots they take, the screen after each of their steps, their programs’ output and, with video, the display without sound. OSMates takes screens and video of its own only while an agent holds the machine, never while you have it. Agents can’t read recordings through OSMates; programs that run as you, an agent’s shell included, can."
                )
                .foregroundStyle(.secondary)
            }
            .disabled(model.configuration == nil)
            Section {
                Button("Show Recordings in Finder") {
                    if let folder = model.recordingsFolder {
                        NSWorkspace.shared.activateFileViewerSelecting([folder])
                    }
                }
                .disabled(model.recordingsFolder == nil)
                .accessibilityIdentifier("settings.showRecordings")
            }
        }
        .formStyle(.grouped)
        .task { await model.refreshRecordings() }
    }
}
