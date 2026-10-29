import OSMatesPresentation
import SwiftUI

// Whether the machine keeps the Mac from sleeping on its own while it runs, applied at once, and what still sleeps the
// Mac (ADR-0109).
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
        }
        .formStyle(.grouped)
        .disabled(model.configuration == nil)
    }
}
