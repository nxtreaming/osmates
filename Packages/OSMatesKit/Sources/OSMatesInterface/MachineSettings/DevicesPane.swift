import OSMatesPresentation
import SwiftUI

// OSMates' own devices that a machine on the engine has only once the person turns them on, each in a section of its
// own: the camera (ADR-0198) and the security key (ADR-0199).
struct DevicesPane: View {
    @Bindable var model: MachineSettingsModel

    var body: some View {
        Form {
            if model.hasCamera {
                CameraSection(model: model)
            }
            if model.hasSecurityKey {
                SecurityKeySection(model: model)
            }
        }
        .formStyle(.grouped)
    }
}
