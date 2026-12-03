import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Testing

// ADR-0221: on a Mac older than macOS 27, New Machine keeps Apple Virtualization's Linux 3D and Secure Boot off with the
// reason, sends neither, and asks no account of a macOS machine, which Setup Assistant sets up.
extension MachineCreatorModelTests {
    // A desktop runs on the OSMates engine with 3D; on Apple Virtualization 3D is off with where it is (ADR-0223).
    @Test func aDesktopOnTheFloorHas3DOnTheEngine() async throws {
        let model = try await makeModel(host: .fakeOnTheFloor)
        try choose("debian-13-desktop", in: model)
        #expect(model.engineTemplate?.engine == .hypervisor)
        #expect(model.offersAcceleratedGraphics && model.hasAcceleratedGraphics)
        #expect(!model.acceleratedGraphicsNeedsMacOS)
        #expect(model.engineFacts?.has == [.battery, .fiveMouseButtons, .acceleratedGraphics, .camera, .securityKey])
        #expect(model.engineFacts?.lacks == [.rosetta])

        model.engine = .virtualization
        #expect(model.takesAcceleratedGraphics && !model.offersAcceleratedGraphics)
        #expect(!model.hasAcceleratedGraphics && model.acceleratedGraphicsNeedsMacOS)
        #expect(model.engineFacts?.has == [.rosetta])
        model.hasAcceleratedGraphics = true
        #expect(model.request?.acceleratedGraphics == nil)
    }

    @Test func aServerThatTakesEitherEngineNamesTheEngineThatHas3D() async throws {
        let model = try await makeModel(host: .fakeOnTheFloor)
        try choose("debian-13", in: model)
        model.display = DisplaySpec(width: 1280, height: 800)
        #expect(model.acceleratedGraphicsNeedsMacOS && model.template?.takesEngineChoice == true)
        model.engine = .hypervisor
        #expect(model.offersAcceleratedGraphics && !model.acceleratedGraphicsNeedsMacOS)
    }

    @Test func secureBootOnTheFloorIsOffWithTheReason() async throws {
        let model = try await makeModel(host: .fakeOnTheFloor)
        try choose("debian-13", in: model)
        #expect(!model.offersSecureBoot && model.secureBootNeedsMacOS)
        model.secureBoot = true
        #expect(model.request?.secureBoot == nil)
    }

    @Test func aMacOSMachineOnTheFloorAsksNoAccount() async throws {
        let model = try await makeModel(host: .fakeOnTheFloor)
        try choose("macos", in: model)
        #expect(!model.setsUpMacOS && !model.takesPassword)
        model.password = "secret"
        model.macLanguage = "en-GB"
        #expect(model.request?.password == nil && model.request?.locale == nil)
        #expect(!model.problems(for: .password).contains { $0.reason == .passwordRequired })
    }

    // Apple's newest image is macOS 27 in the fakes, which needs 26.6 on the Mac.
    @Test func appleNewestMacOS27NeedsMacOS26Point6() async throws {
        for (version, refused) in [(MacOSVersion(26, 5), true), (MacOSVersion(26, 6), false)] {
            var host = HostCapacity.fake
            host.macOS = HostMacOS(version)
            let model = try await makeModel(host: host)
            await model.load()
            #expect(model.latestRestoreImage != nil)
            #expect((model.latestRestoreImageNeedsMacOS != nil) == refused, "\(version)")
        }
        let floor = try await makeModel(host: .fakeOnTheFloor)
        await floor.load()
        let explanation = try #require(floor.latestRestoreImageNeedsMacOS)
        #expect(
            explanation.problem.description
                == "This Mac doesn't install or run macOS 27, which needs macOS 26.6 or later.")
    }

    @Test func theSameChoicesOnMacOS27() async throws {
        let model = try await makeModel()
        try choose("debian-13-desktop", in: model)
        #expect(model.offersAcceleratedGraphics && model.hasAcceleratedGraphics)
        #expect(!model.acceleratedGraphicsNeedsMacOS && !model.secureBootNeedsMacOS)
        // On 27 a desktop starts on Apple Virtualization, with the engine its other choice (ADR-0223).
        #expect(model.engineTemplate?.engine == .virtualization)
        #expect(model.engineFacts?.has == [.rosetta, .secureBoot])
        model.engine = .hypervisor
        #expect(model.offersAcceleratedGraphics && model.hasAcceleratedGraphics)
        #expect(model.engineFacts?.lacks == [.rosetta, .secureBoot])
        try choose("debian-13", in: model)
        model.engine = .hypervisor
        #expect(!model.secureBootNeedsMacOS, "the OSMates engine has no Secure Boot on any macOS")
        try choose("macos", in: model)
        #expect(model.setsUpMacOS && model.takesPassword)
    }
}
