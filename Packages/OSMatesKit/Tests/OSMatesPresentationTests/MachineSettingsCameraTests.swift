import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Testing

// The Devices pane's camera is an engine machine's, off until the person turns it on, and its changes go through
// osmatesd (ADR-0198).
extension MachineSettingsModelTests {
    @Test func onlyEngineMachinesHaveTheCamera() async throws {
        let linux = try await model(try await machine())
        #expect(!linux.hasCamera && linux.camera == nil)
        let windows = try await model(try await windows("win"))
        #expect(windows.hasCamera)
        #expect(windows.camera?.settings == .off && windows.camera?.state == .off)
    }

    // A Linux machine on the engine, whose spec boots its firmware.
    func onTheEngine(_ name: String) async throws -> MachineConfiguration {
        var machine = try await machine(name)
        machine.chosenEngine = .hypervisor
        machine.processor = .standard
        machine.secureBoot = nil
        try await store.update(machine)
        return machine
    }

    @Test func turnsTheCameraOnAndChoosesTheMacsCamera() async throws {
        let machine = try await onTheEngine("win")
        let model = MachineSettingsModel(
            machine: machine.id, service: service, jobs: jobs, memory: memory,
            timing: MachineSettingsModel.Timing(eventWait: .milliseconds(100), retry: .milliseconds(20)),
            cameras: FakeMacCameraList([MacCameraChoice(id: "0x8020000005ac8514", name: "FaceTime HD Camera")]))
        #expect(await model.load())
        await model.setCameraDevice("0x8020000005ac8514")
        await model.setCamera(true)
        #expect(model.camera?.settings == CameraSettings(on: true, device: "0x8020000005ac8514"))
        #expect(model.error(of: .camera) == nil && model.error(of: .cameraDevice) == nil)
        let stored = try await store.machines().first { $0.name == "win" }
        #expect(stored?.camera == CameraSettings(on: true, device: "0x8020000005ac8514"))
        #expect(model.macCameras.map(\.name) == ["FaceTime HD Camera"])
    }

    // A camera the setting names that the Mac does not have now stays a choice, by its name.
    @Test func keepsTheChosenCameraWhileItIsAway() async throws {
        var machine = try await onTheEngine("win")
        machine.camera = CameraSettings(on: true, device: "Desk View Camera")
        try await store.update(machine)
        let model = MachineSettingsModel(
            machine: machine.id, service: service, jobs: jobs, memory: memory,
            cameras: FakeMacCameraList([MacCameraChoice(id: "0x8020000005ac8514", name: "FaceTime HD Camera")]))
        #expect(await model.load())
        #expect(model.macCameras.map(\.id) == ["Desk View Camera", "0x8020000005ac8514"])
        #expect(model.macCameraSelection(among: model.macCameras) == "Desk View Camera")
    }

    // A camera the setting names by its name, as `vm set --camera-device` takes it, is that camera in the picker.
    @Test func picksTheCameraTheSettingNamesByItsName() async throws {
        var machine = try await onTheEngine("win")
        machine.camera = CameraSettings(on: true, device: "FaceTime HD Camera")
        try await store.update(machine)
        let model = MachineSettingsModel(
            machine: machine.id, service: service, jobs: jobs, memory: memory,
            cameras: FakeMacCameraList([MacCameraChoice(id: "0x8020000005ac8514", name: "FaceTime HD Camera")]))
        #expect(await model.load())
        #expect(model.macCameras.map(\.id) == ["0x8020000005ac8514"])
        #expect(model.macCameraSelection(among: model.macCameras) == "0x8020000005ac8514")
    }
}
