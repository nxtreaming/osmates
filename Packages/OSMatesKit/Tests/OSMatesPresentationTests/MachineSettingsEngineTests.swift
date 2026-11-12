import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Testing

// The Hardware pane names the engine a machine was created on, which it keeps, and for Linux what that engine gave and
// took away against the other (ADR-0187).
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
        #expect(engine.engineFacts?.lacks == [.rosetta, .secureBoot, .acceleratedGraphics])
        #expect(!engine.hasRosetta && !engine.hasSecureBoot && engine.hasSound)

        let framework = try await model(try await machine("framework"), pane: .hardware)
        #expect(framework.engine == .virtualization)
        #expect(framework.engineFacts?.has == [])
        #expect(framework.engineFacts?.lacks == [.battery, .fiveMouseButtons, .sound])

        let windows = try await model(try await windows("windows"), pane: .hardware)
        #expect(windows.engine == .hypervisor && windows.engineFacts == nil, "Windows has one engine")
    }
}
