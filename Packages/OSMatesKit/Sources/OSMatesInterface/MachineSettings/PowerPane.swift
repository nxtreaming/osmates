import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// Keep awake applies at once (ADR-0109); Start at Login needs osmatesd's login job (ADR-0123).
struct PowerPane: View {
    let model: MachineSettingsModel

    var body: some View {
        Form {
            Section {
                Toggle(
                    isOn: Binding(
                        get: { model.keepsMacAwake },
                        set: { on in Task { await model.setKeepsMacAwake(on) } })
                ) {
                    Text("Keep This Mac Awake While It Runs", bundle: .module)
                }
                .accessibilityIdentifier("settings.keepAwake")
                SettingProblem(model.error(of: .keepsMacAwake))
                if model.isKeepingMacAwake {
                    Text("Keeping the Mac awake now", bundle: .module)
                        .accessibilityIdentifier("settings.keepingAwake")
                }
            } footer: {
                Text(
                    "Closing the lid, choosing Sleep from the Apple menu or a low battery still puts the Mac to sleep. The machine then pauses, and continues when the Mac wakes. The display still turns off.",
                    bundle: .module
                )
                .foregroundStyle(.primary)
                .accessibilityIdentifier("settings.keepAwakeFooter")
            }
            Section {
                Toggle(
                    isOn: Binding(
                        get: { model.startsAtLogin },
                        set: { on in Task { await model.setStartsAtLogin(on) } })
                ) {
                    Text("Start at Login", bundle: .module)
                }
                .disabled(!model.canStartAtLogin)
                .accessibilityIdentifier("settings.startAtLogin")
                if let refusal = model.startAtLoginRefusal {
                    Text(verbatim: refusal)
                        .accessibilityIdentifier("settings.startAtLoginRefusal")
                }
                SettingProblem(model.error(of: .startsAtLogin))
                if model.loginItemMissing {
                    LabeledContent {
                        Button {
                            Task { await model.registerLoginJob() }
                        } label: {
                            Text("Register", bundle: .module)
                        }
                        .accessibilityIdentifier("settings.registerLoginItem")
                    } label: {
                        Label {
                            Text(
                                "OSMates’ login item isn’t registered, so “\(model.name)” won’t start at login.",
                                bundle: .module)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .symbolRenderingMode(.multicolor)
                                .accessibilityHidden(true)
                        }
                    }
                    if let problem = model.loginItemProblem {
                        ExplanationView(problem)
                            .accessibilityIdentifier("settings.loginItemProblem")
                    }
                }
            } footer: {
                Text(
                    "It starts without a window, or continues where it was suspended. After the Mac restarts, it starts once someone logs in. With FileVault on, macOS can’t log in by itself, so after a power loss the Mac waits at its login screen until someone does.",
                    bundle: .module
                )
                .foregroundStyle(.primary)
                .accessibilityIdentifier("settings.startAtLoginFooter")
            }
        }
        .formStyle(.grouped)
        .disabled(model.configuration == nil)
        .onAppear { model.refreshLoginItem() }
    }
}
