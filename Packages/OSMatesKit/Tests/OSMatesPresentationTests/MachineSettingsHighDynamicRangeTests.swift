import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Testing

// Machine Settings offers HDR only where the guest's driver draws it on a screen that shows EDR, which no guest's does
// yet; the setting change still gives a Windows machine the HDR EDID, and its answer says the guest stays SDR. A
// machine that has it on keeps the switch to turn it off (ADR-0206).
extension MachineSettingsModelTests {
    @Test func offersHDROnlyWhereTheGuestDrawsIt() async throws {
        let machine = try await windows("win", display: DisplaySpec(width: 2880, height: 1800, scale: 2))
        let model = try await model(machine, pane: .display)
        #expect(!model.offersHighDynamicRange(screenShowsExtendedRange: true) && !model.highDynamicRange)
        #expect(!model.offersHighDynamicRange(screenShowsExtendedRange: false))
    }

    @Test func setsHDROnWindowsWithTheDriversCost() async throws {
        let machine = try await windows("win", display: DisplaySpec(width: 2880, height: 1800, scale: 2))
        let on = try await service.change(.highDynamicRange(true), of: machine.name)
        #expect(on.configuration?.highDynamicRange == true && on.guestDrawsNoHighDynamicRange == true)
        #expect(try await library.machine(named: machine.name).highDynamicRange == true)
        let model = try await model(machine, pane: .display)
        #expect(model.highDynamicRange && model.offersHighDynamicRange(screenShowsExtendedRange: false))
        await model.setHighDynamicRange(false)
        #expect(model.error(of: .highDynamicRange) == nil && !model.highDynamicRange)
        #expect(try await library.machine(named: machine.name).highDynamicRange == nil)
    }

    @Test func refusesHDRWhereNoEDIDSaysIt() async throws {
        var linux = try await machine()
        linux.display = DisplaySpec(width: 1280, height: 800)
        try await store.update(linux)
        await #expect(throws: ServiceError.settingOutOfRange(DisplayError.highDynamicRangeUnavailable.description)) {
            _ = try await service.change(.highDynamicRange(true), of: linux.name)
        }
        #expect(try await library.machine(named: linux.name).highDynamicRange == nil)
    }
}
