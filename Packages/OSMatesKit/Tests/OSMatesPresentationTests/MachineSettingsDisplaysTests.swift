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
        let windows = try await model(try await windows("win"), pane: .display)
        #expect(!windows.offersDisplayCount && windows.displayCount == 1)

        var linux = try await machine()
        linux.display = DisplaySpec(width: 1280, height: 800)
        try await store.update(linux)
        let framework = try await model(linux, pane: .display)
        #expect(!framework.offersDisplayCount, "Linux on Virtualization.framework has one display")

        let engine = try await linuxOnTheEngine("engine")
        #expect(engine.engine == .hypervisor)
        let model = try await model(engine, pane: .display)
        #expect(model.offersDisplayCount && model.displayCount == 1)
    }

    @Test func setsDisplaysOnWindowsWithTheDriversCost() async throws {
        let machine = try await windows("win", display: DisplaySpec(width: 2560, height: 1600, scale: 2))
        let two = try await service.change(.displayCount(2), of: machine.name)
        #expect(two.configuration?.displayCount == 2 && two.guestDrawsOneDisplay == true)
        #expect(try await library.machine(named: machine.name).displayCount == 2)
        let model = try await model(machine, pane: .display)
        #expect(model.displayCount == 2 && !model.offersDisplayCount)

        let one = try await service.change(.displayCount(1), of: machine.name)
        #expect(one.configuration?.displayCount == nil && one.guestDrawsOneDisplay == nil)
    }

    @Test func setsDisplaysOnLinuxOnTheEngineWithoutTheDriversCost() async throws {
        let machine = try await linuxOnTheEngine("engine")
        let model = try await model(machine, pane: .display)
        await model.setDisplayCount(3)
        #expect(model.error(of: .displayCount) == nil)
        #expect(model.displayCount == 3 && model.offersDisplayCount)
        #expect(try await library.machine(named: machine.name).displayCount == 3)
        let info = try await service.info(of: machine.name, includingSpace: false)
        #expect(info.configuration?.displayCount == 3 && info.guestDrawsOneDisplay == nil)

        let two = try await service.change(.displayCount(2), of: machine.name)
        #expect(two.configuration?.displayCount == 2 && two.guestDrawsOneDisplay == nil)
    }

    @Test func refusesDisplaysOnLinuxOnVirtualization() async throws {
        var linux = try await machine()
        linux.display = DisplaySpec(width: 1280, height: 800)
        try await store.update(linux)
        await #expect(throws: ServiceError.settingOutOfRange(DisplayError.countUnavailable.description)) {
            _ = try await service.change(.displayCount(2), of: linux.name)
        }
        #expect(try await library.machine(named: linux.name).displayCount == nil)
    }
}
