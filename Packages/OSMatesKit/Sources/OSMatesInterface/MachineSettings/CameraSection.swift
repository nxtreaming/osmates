import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// The machine's camera and the Mac's camera that feeds it, which apply at once (ADR-0198).
struct CameraSection: View {
    let model: MachineSettingsModel

    var body: some View {
        let camera = model.camera
        let macCameras = model.macCameras
        Section {
            Toggle(
                isOn: Binding(
                    get: { camera?.settings.on ?? false },
                    set: { on in Task { await model.setCamera(on) } })
            ) {
                Text(MachineSettingsItem.camera.title)
                Text(
                    "A USB camera in Windows and Linux that shows what the Mac’s camera sees. macOS asks once whether OSMates may use the camera.",
                    bundle: .module)
            }
            .disabled(model.configuration == nil || model.applying.contains(.camera))
            .accessibilityIdentifier("settings.camera")
            .settingsItem(.camera)
            SettingProblem(model.error(of: .camera))
            Picker(
                selection: Binding(
                    get: { model.macCameraSelection(among: macCameras) },
                    set: { device in Task { await model.setCameraDevice(device) } })
            ) {
                Text("Preferred by macOS", bundle: .module).tag(String?.none)
                ForEach(macCameras) { choice in
                    Text(verbatim: choice.name).tag(String?.some(choice.id))
                }
            } label: {
                Text(MachineSettingsItem.macCamera.title)
            }
            .disabled(model.configuration == nil || model.applying.contains(.cameraDevice))
            .accessibilityIdentifier("settings.cameraDevice")
            .settingsItem(.macCamera)
            SettingProblem(model.error(of: .cameraDevice))
            if let camera, camera.settings.on {
                LabeledContent {
                    Text(verbatim: CameraWords.line(camera.state, device: camera.device))
                } label: {
                    Text("Status", bundle: .module)
                }
                .accessibilityIdentifier("settings.cameraStatus")
                .settingsItem(member: .camera)
            }
        } footer: {
            Text(
                "The camera light comes on while the machine uses the camera. While an agent drives the machine, the machine sees black. Clones start with the camera off.",
                bundle: .module
            )
            .foregroundStyle(.secondary)
            .accessibilityIdentifier("settings.cameraFooter")
        }
    }
}
