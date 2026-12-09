import AppKit
import Testing

@testable import OSMatesInterface

// The toolbar's Apps Only item, in the palette of a Windows machine on the engine (ADR-0249 point 2).
@MainActor
@Suite struct MachineToolbarAppsOnlyTests {
    @Test func offersAppsOnlyInThePaletteOfMachinesThatShowIt() {
        let bar = NSToolbar(identifier: "tests")
        let offered = MachineToolbar(trailing: [], offersAppsOnly: true, keysMenu: { NSMenu() })
        #expect(offered.toolbarAllowedItemIdentifiers(bar).contains(MachineToolbar.appsOnly))
        #expect(!offered.toolbarDefaultItemIdentifiers(bar).contains(MachineToolbar.appsOnly))
        let item = offered.toolbar(bar, itemForItemIdentifier: MachineToolbar.appsOnly, willBeInsertedIntoToolbar: true)
        #expect(item?.label == "Apps Only" && item?.paletteLabel == "Apps Only")
        #expect(item?.action == #selector(MachineWindowActions.toggleAppsOnly(_:)))
        #expect(item?.image != nil)
        let plain = MachineToolbar(trailing: [], keysMenu: { NSMenu() })
        #expect(!plain.toolbarAllowedItemIdentifiers(bar).contains(MachineToolbar.appsOnly))
    }
}
