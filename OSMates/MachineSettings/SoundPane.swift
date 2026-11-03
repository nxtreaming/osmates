import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// A machine's mute and microphone, and what the Mac does with each: at once on the engine, from the next start on
// Virtualization.framework, whose run keeps the sound it started with (ADR-0079 point 8, ADR-0099, ADR-0144).
struct SoundPane: View {
    let model: MachineSettingsModel

    var body: some View {
        let sound = model.sound
        let nextStart = model.soundAppliesAtNextStart
        Form {
            if let thisRun = model.soundOfThisRun {
                Section {
                    LabeledContent("This Run", value: SoundText.run(thisRun))
                } footer: {
                    Text("The machine keeps the sound it started with until it shuts down.")
                        .foregroundStyle(.secondary)
                }
            }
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
                if nextStart {
                    Text(
                        "Unmuted, the Mac plays this machine on its default output from the machine’s next start; muted, it plays nothing. OSMates shows no levels for it. Machines that agents make or clone, and throwaway runs, start muted."
                    )
                    .foregroundStyle(.secondary)
                } else {
                    Text(
                        "Muted, the Mac plays nothing from this machine, and the guest still plays. Machines that agents make or clone, and throwaway runs, start muted."
                    )
                    .foregroundStyle(.secondary)
                }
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
                if nextStart {
                    Text(
                        "On, the guest hears the Mac’s default input from the machine’s next start, and macOS asks once for OSMates; off, it records silence and macOS doesn’t ask. No agent drives the machine while its run hears the microphone, and a run started while an agent’s session holds the machine records silence: end the session, then restart it. Every machine and clone starts with it off."
                    )
                    .foregroundStyle(.secondary)
                } else {
                    Text(
                        "Off, the guest records silence and macOS doesn’t ask. On, macOS asks once for OSMates, and the guest hears the Mac’s microphone only while it records and no agent drives the machine. Every machine and clone starts with it off."
                    )
                    .foregroundStyle(.secondary)
                }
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
        case .connected: String(localized: "On for this run")
        case .untilStop: String(localized: "Off from the next start; this run still hears the Mac’s microphone")
        case .nextStart: String(localized: "On from the next start that no agent’s session holds")
        }
    }

    static func run(_ sound: FrameworkSound) -> String {
        switch (sound.plays, sound.records) {
        case (true, true): String(localized: "Plays, and hears the Mac’s microphone until the machine stops")
        case (true, false): String(localized: "Plays, and records silence")
        case (false, true): String(localized: "Muted, and hears the Mac’s microphone until the machine stops")
        case (false, false): String(localized: "Muted, and records silence")
        }
    }
}
