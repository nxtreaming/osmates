import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Testing

// Machine Settings offers Displays only where the guest draws every display. The setting change still gives a Windows
// machine more, and its answer says the guest draws one of them (ADR-0188).
extension MachineSettingsModelTests {
    func linuxOnTheEngine(_ name: String) async throws -> MachineConfiguration {
        try await supervisor.createMachine(
            MachineRequest(
                name: name, image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30,
                display: DisplaySpec(width: 1280, height: 800), engine: .hypervisor))
    }

    @Test func offersDisplaysOnlyWhereTheGuestDrawsEveryOne() async throws {
        let windows = try await model(try await windows("win"))
        #expect(!windows.offersDisplayCount && windows.displayCount == 1)

        var linux = try await machine()
        linux.display = DisplaySpec(width: 1280, height: 800)
        try await store.update(linux)
        let framework = try await model(linux)
        #expect(!framework.offersDisplayCount, "Linux on Virtualization.framework has one display")

        let engine = try await linuxOnTheEngine("engine")
        #expect(engine.engine == .hypervisor)
        let model = try await model(engine)
        #expect(model.offersDisplayCount && model.displayCount == 1)
    }

    @Test func setsDisplaysOnWindowsWithTheDriversCost() async throws {
        let machine = try await windows("win", display: DisplaySpec(width: 2560, height: 1600, scale: 2))
        let two = try await service.change(.displayCount(2), of: machine.name)
        #expect(two.configuration?.displayCount == 2 && two.guestDrawsOneDisplay == true)
        #expect(try await library.machine(named: machine.name).displayCount == 2)
        let model = try await model(machine)
        #expect(model.displayCount == 2 && !model.offersDisplayCount)

        let one = try await service.change(.displayCount(1), of: machine.name)
        #expect(one.configuration?.displayCount == nil && one.guestDrawsOneDisplay == nil)
    }

    @Test func setsDisplaysOnLinuxOnTheEngineWithoutTheDriversCost() async throws {
        let machine = try await linuxOnTheEngine("engine")
        let model = try await model(machine)
        await model.setDisplayCount(3)
        #expect(model.error(of: .displayCount) == nil)
        #expect(model.displayCount == 3 && model.offersDisplayCount)
        #expect(try await library.machine(named: machine.name).displayCount == 3)
        let info = try await service.info(of: machine.name, includingSpace: false)
        #expect(info.configuration?.displayCount == 3 && info.guestDrawsOneDisplay == nil)

        let two = try await service.change(.displayCount(2), of: machine.name)
        #expect(two.configuration?.displayCount == 2 && two.guestDrawsOneDisplay == nil)
    }

    // Without 3D acceleration Apple Virtualization shows one display; with it, up to 4, and the pane says why it has
    // one otherwise (ADR-0226).
    @Test func refusesDisplaysOnLinuxOnVirtualizationWithout3D() async throws {
        var linux = try await machine()
        linux.display = DisplaySpec(width: 1280, height: 800)
        try await store.update(linux)
        await #expect(
            throws: ServiceError.settingOutOfRange(DisplayError.countUnavailable(.linuxWithout3D).description)
        ) {
            _ = try await service.change(.displayCount(2), of: linux.name)
        }
        #expect(try await library.machine(named: linux.name).displayCount == nil)
        let model = try await model(linux)
        #expect(!model.offersDisplayCount && model.oneDisplayReason == .linuxWithout3D)
    }

    @Test func offersDisplaysOnLinuxOnVirtualizationWith3D() async throws {
        var linux = try await machine()
        linux.display = DisplaySpec(width: 1280, height: 800)
        linux.acceleratedGraphics = true
        try await store.update(linux)
        let model = try await model(linux)
        #expect(model.offersDisplayCount && model.oneDisplayReason == nil)
        await model.setDisplayCount(3)
        #expect(model.error(of: .displayCount) == nil && model.displayCount == 3)
        #expect(try await library.machine(named: linux.name).displayCount == 3)

        let off = try await service.change(.acceleratedGraphics(false), of: linux.name)
        #expect(off.configuration?.displayCount == 3 && off.oneDisplay == .linuxWithout3D, "the count stays")
    }
}
