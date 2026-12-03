import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// The machine's security key, off until the person turns it on; turned off, its passkeys are erased (ADR-0199).
struct SecurityKeySection: View {
    @Bindable var model: MachineSettingsModel
    @State private var confirmsOff = false

    var body: some View {
        Section {
            Toggle(
                isOn: Binding(
                    get: { model.securityKey },
                    set: { on in
                        if on {
                            Task { await model.setSecurityKey(true) }
                        } else {
                            confirmsOff = true
                        }
                    })
            ) {
                Text(MachineSettingsItem.securityKey.title)
                Text(
                    "A FIDO2 security key for passkeys in Windows and Linux. Each time a site uses it, OSMates asks you on this Mac, with Touch ID or your password.",
                    bundle: .module)
            }
            .disabled(!model.isHardwareEditable || model.applying.contains(.securityKey))
            .accessibilityIdentifier("settings.securityKey")
            .settingsItem(.securityKey)
            SettingProblem(model.error(of: .securityKey))
        } footer: {
            Text(
                "Its passkeys stay in this machine on this Mac: a clone gets none, and turning the key off or deleting the machine erases them. Shut the machine down to change this.",
                bundle: .module
            )
            .foregroundStyle(.secondary)
            .accessibilityIdentifier("settings.securityKeyFooter")
        }
        .alert(
            Text("Turn off the security key of “\(model.name)”?", bundle: .module, comment: "The machine's name"),
            isPresented: $confirmsOff
        ) {
            Button(role: .destructive) {
                Task { await model.setSecurityKey(false) }
            } label: {
                Text("Turn Off and Erase", bundle: .module)
            }
            Button(role: .cancel) {
            } label: {
                Text("Cancel", bundle: .module)
            }
        } message: {
            Text("Its passkeys are erased, and sites can’t sign in with them anymore.", bundle: .module)
        }
    }
}
