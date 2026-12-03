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
        #expect(!model.hasAcceleratedGraphics && model.acceleratedGraphicsNeedsMacOS)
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

    @Test func theSameChoicesOnMacOS27() async throws {
        let model = try await makeModel()
        try choose("debian-13-desktop", in: model)
        #expect(model.offersAcceleratedGraphics && model.hasAcceleratedGraphics)
        #expect(!model.acceleratedGraphicsNeedsMacOS && !model.secureBootNeedsMacOS)
        try choose("debian-13", in: model)
        model.engine = .hypervisor
        #expect(!model.secureBootNeedsMacOS, "the OSMates engine has no Secure Boot on any macOS")
        try choose("macos", in: model)
        #expect(model.setsUpMacOS && model.takesPassword)
    }
}
