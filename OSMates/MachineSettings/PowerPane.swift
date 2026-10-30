import OSMatesPresentation
import SwiftUI

// Whether the machine keeps the Mac from sleeping on its own while it runs, applied at once, and what still sleeps the
// Mac (ADR-0109); whether it starts when the person logs in, and what a restart and FileVault do to that (ADR-0123).
struct PowerPane: View {
    let model: MachineSettingsModel

    var body: some View {
        Form {
            Section {
                Toggle(
                    "Prevent automatic sleeping while this machine runs",
                    isOn: Binding(
                        get: { model.keepsMacAwake },
                        set: { on in Task { await model.setKeepsMacAwake(on) } })
                )
                .accessibilityIdentifier("settings.keepAwake")
                ErrorText(error: model.error(of: .keepsMacAwake))
                if model.isKeepingMacAwake {
                    Text("Keeping the Mac awake now")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("settings.keepingAwake")
                }
            } footer: {
                Text(
                    "Closing the lid, choosing Sleep from the Apple menu or a low battery still puts the Mac to sleep. The machine then pauses, and continues when the Mac wakes. The display still turns off."
                )
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("settings.keepAwakeFooter")
            }
            Section {
                Toggle(
                    "Start this machine when you log in",
                    isOn: Binding(
                        get: { model.startsAtLogin },
                        set: { on in Task { await model.setStartsAtLogin(on) } })
                )
                .disabled(!model.canStartAtLogin)
                .help(model.startAtLoginRefusal ?? "")
                .accessibilityIdentifier("settings.startAtLogin")
                ErrorText(error: model.error(of: .startsAtLogin))
                if model.loginItemMissing {
                    HStack {
                        Text("OSMates’ login item isn’t registered, so this machine won’t start at login.")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Register") { Task { await model.registerLoginJob() } }
                            .accessibilityIdentifier("settings.registerLoginItem")
                    }
                    if let problem = model.loginItemProblem {
                        Text(verbatim: problem.description)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .accessibilityIdentifier("settings.loginItemProblem")
                    }
                }
            } footer: {
                Text(
                    "It starts without a window, or continues where it was suspended. After the Mac restarts, it starts once someone logs in. With FileVault on, macOS can’t log in by itself, so after a power loss the Mac waits at its login screen until someone does."
                )
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("settings.startAtLoginFooter")
            }
        }
        .formStyle(.grouped)
        .disabled(model.configuration == nil)
        .onAppear { model.refreshLoginItem() }
    }
}
