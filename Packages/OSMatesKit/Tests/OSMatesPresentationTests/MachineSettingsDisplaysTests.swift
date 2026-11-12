import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Testing

// Machine Settings offers Displays only where the guest draws every display. The setting change still gives a Windows
// machine more, and its answer says the guest draws one of them (ADR-0188).
extension MachineSettingsModelTests {
    @Test func offersDisplaysOnlyWhereTheGuestDrawsEveryOne() async throws {
        let windows = try await model(try await windows("win"), pane: .display)
        #expect(!windows.offersDisplayCount && windows.displayCount == 1)

        var linux = try await machine()
        linux.display = DisplaySpec(width: 1280, height: 800)
        try await store.update(linux)
        let model = try await model(linux, pane: .display)
        #expect(!model.offersDisplayCount, "the library's Linux machines run on Virtualization.framework")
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
}
