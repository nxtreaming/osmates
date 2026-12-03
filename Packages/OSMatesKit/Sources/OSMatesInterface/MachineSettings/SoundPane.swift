import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// At once on the engine; a Virtualization.framework run keeps the sound it started with (ADR-0099, ADR-0144).
struct SoundPane: View {
    let model: MachineSettingsModel

    var body: some View {
        let sound = model.sound
        let nextStart = model.soundAppliesAtNextStart
        Form {
            Section {
                Toggle(
                    isOn: Binding(
                        get: { sound?.settings.muted ?? true },
                        set: { muted in Task { await model.setMuted(muted) } })
                ) {
                    Text(MachineSettingsItem.mute.title)
                }
                .accessibilityIdentifier("settings.mute")
                .settingsItem(.mute)
                SettingProblem(model.error(of: .mute))
                Toggle(
                    isOn: Binding(
                        get: { sound?.settings.microphone ?? false },
                        set: { on in Task { await model.setMicrophone(on) } })
                ) {
                    Text(MachineSettingsItem.microphone.title)
                }
                .accessibilityIdentifier("settings.microphone")
                .settingsItem(.microphone)
                SettingProblem(model.error(of: .microphone))
            } footer: {
                Text(verbatim: MachineSettingsWords.soundApplies(atNextStart: nextStart))
                    .foregroundStyle(.primary)
                    .accessibilityIdentifier("settings.soundApplies")
            }
            if let sound {
                Section {
                    ForEach(SoundWords.lines(sound), id: \.self) { line in
                        Text(verbatim: line)
                    }
                } header: {
                    Text("Status", bundle: .module)
                } footer: {
                    Text(verbatim: MachineSettingsWords.soundFacts(atNextStart: nextStart))
                        .foregroundStyle(.primary)
                }
            }
        }
        .formStyle(.grouped)
        .disabled(model.configuration == nil)
    }
}
