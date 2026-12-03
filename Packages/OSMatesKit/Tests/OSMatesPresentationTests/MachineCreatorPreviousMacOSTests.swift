import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Testing

// ADR-0221: on a Mac older than macOS 27, New Machine keeps Apple Virtualization's Linux 3D and Secure Boot off with the
// reason, sends neither, and asks no account of a macOS machine, which Setup Assistant sets up.
extension MachineCreatorModelTests {
    @Test func aDesktopOnTheFloorStarts3DOffWithTheReason() async throws {
        let model = try await makeModel(host: .fakeOnTheFloor)
        try choose("debian-13-desktop", in: model)

        #expect(model.takesAcceleratedGraphics && !model.offersAcceleratedGraphics)
        #expect(!model.hasAcceleratedGraphics)
        #expect(
            model.acceleratedGraphicsRefusal
                == "This Mac doesn't offer 3D acceleration on Apple Virtualization, which needs macOS 27 or later.")
        model.hasAcceleratedGraphics = true
        #expect(model.request?.acceleratedGraphics == nil)
    }

    @Test func aServerThatTakesEitherEngineNamesTheEngineThatHas3D() async throws {
        let model = try await makeModel(host: .fakeOnTheFloor)
        try choose("debian-13", in: model)
        model.display = DisplaySpec(width: 1280, height: 800)
        #expect(model.acceleratedGraphicsRefusal?.hasSuffix("The OSMates engine has it.") == true)
        model.engine = .hypervisor
        #expect(model.offersAcceleratedGraphics && model.acceleratedGraphicsRefusal == nil)
    }

    @Test func secureBootOnTheFloorIsOffWithTheReason() async throws {
        let model = try await makeModel(host: .fakeOnTheFloor)
        try choose("debian-13", in: model)
        #expect(!model.offersSecureBoot)
        #expect(
            model.secureBootRefusal
                == "This Mac doesn't offer Secure Boot on Apple Virtualization, which needs macOS 27 or later.")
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

    @Test func theSameChoicesOnMacOS27() async throws {
        let model = try await makeModel()
        try choose("debian-13-desktop", in: model)
        #expect(model.offersAcceleratedGraphics && model.hasAcceleratedGraphics)
        #expect(model.acceleratedGraphicsRefusal == nil && model.secureBootRefusal == nil)
        try choose("macos", in: model)
        #expect(model.setsUpMacOS && model.takesPassword)
    }
}
