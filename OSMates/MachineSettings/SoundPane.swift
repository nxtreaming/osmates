import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// An engine machine's mute and microphone, applied at once, and what the Mac does with each (ADR-0079 point 8,
// ADR-0099).
struct SoundPane: View {
    let model: MachineSettingsModel

    var body: some View {
        let sound = model.sound
        Form {
            Section {
                Toggle(
                    "Mute",
                    isOn: Binding(
                        get: { sound?.settings.muted ?? true },
                        set: { muted in Task { await model.setMuted(muted) } })
                )
                .accessibilityIdentifier("settings.mute")
                ErrorText(error: model.error(of: .mute))
                LabeledContent("Plays On", value: SoundText.output(sound))
            } header: {
                Text("Output")
            } footer: {
                Text(
                    "Muted, the Mac plays nothing from this machine, and the guest still plays. Machines that agents make or clone, and throwaway runs, start muted."
                )
                .foregroundStyle(.secondary)
            }
            Section {
                Toggle(
                    "Microphone",
                    isOn: Binding(
                        get: { sound?.settings.microphone ?? false },
                        set: { on in Task { await model.setMicrophone(on) } })
                )
                .accessibilityIdentifier("settings.microphone")
                ErrorText(error: model.error(of: .microphone))
                LabeledContent("Status", value: SoundText.microphone(sound))
            } header: {
                Text("Input")
            } footer: {
                Text(
                    "Off, the guest records silence and macOS doesn’t ask. On, macOS asks once for OSMates, and the guest hears the Mac’s microphone only while it records and no agent drives the machine. Every machine and clone starts with it off."
                )
                .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .disabled(model.configuration == nil)
    }
}

enum SoundText {
    static func output(_ sound: SoundStatus?) -> String {
        guard let sound, !sound.settings.muted else { return String(localized: "Nothing, muted") }
        return sound.output?.device ?? String(localized: "The Mac’s output, when the guest plays")
    }

    static func microphone(_ sound: SoundStatus?) -> String {
        switch sound?.microphone ?? .off {
        case .off: String(localized: "Off")
        case .idle: String(localized: "On, the guest records nothing now")
        case .asking: String(localized: "Waiting for your answer to macOS")
        case .denied:
            String(localized: "macOS denied it: allow OSMates in System Settings > Privacy & Security > Microphone")
        case .live:
            sound?.input?.device.map { String(localized: "Recording from \($0)") } ?? String(localized: "Recording")
        case .heldForAgent: String(localized: "Held while an agent drives the machine")
        case .unavailable: String(localized: "The Mac’s microphone did not start")
        }
    }
}
