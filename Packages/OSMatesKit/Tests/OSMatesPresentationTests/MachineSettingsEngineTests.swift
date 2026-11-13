import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Testing

// A machine keeps the engine it was created on (ADR-0187).
extension MachineSettingsModelTests {
    @Test func hardwareNamesTheEngineAndWhatItChanges() async throws {
        var onTheEngine = try await machine("engine")
        onTheEngine.chosenEngine = .hypervisor
        onTheEngine.processor = .standard
        onTheEngine.secureBoot = nil
        onTheEngine.sound = SoundSettings(muted: false, microphone: false)
        try await store.update(onTheEngine)
        let engine = try await model(onTheEngine, pane: .hardware)
        #expect(engine.engine == .hypervisor)
        #expect(engine.engineFacts?.has == [.battery, .fiveMouseButtons, .sound])
        #expect(engine.engineFacts?.lacks == [.rosetta, .secureBoot])
        #expect(!engine.hasRosetta && !engine.hasSecureBoot && engine.hasSound)
        #expect(!engine.hasAcceleratedGraphics, "no display")

        let framework = try await model(try await machine("framework"), pane: .hardware)
        #expect(framework.engine == .virtualization)
        #expect(framework.engineFacts?.has == [])
        #expect(framework.engineFacts?.lacks == [.battery, .fiveMouseButtons, .sound, .camera, .securityKey])

        let windows = try await model(try await windows("windows"), pane: .hardware)
        #expect(windows.engine == .hypervisor && windows.engineFacts == nil, "Windows has one engine")
    }
}
