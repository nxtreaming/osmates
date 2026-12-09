import OSMatesDomain
import OSMatesPresentation
import Testing

// An app window's keys (ADR-0249 point 11): the keys its host's own menus took, and ⌃⌘A for Show Desktop.
extension KeyRouterTests {
    // ⌘Q went to the host's Quit before the router saw it: Command around it taps no Windows key, and nothing of it
    // reaches the guest.
    @Test(arguments: [ShortcutProfile.pc, .mac])
    func aKeyTheHostsMenusTookLeavesCommandAlone(style: ShortcutProfile) {
        let keys = Router(style: style)
        #expect(keys.down(.command) == [])
        #expect(keys.describe(keys.router.route(.menusTook(.q), "q↓", macModifiers: [.command]).steps) == [])
        #expect(keys.up(.command) == [], "no Windows key tap")
        #expect(keys.router.held.isEmpty)
        let tapped = Router(style: .pc)
        _ = tapped.down(.command)
        #expect(tapped.up(.command) == ["command↓", "command↑"], "a lone tap is the Windows key")
    }

    @Test func controlCommandAGoesToTheMenus() {
        let mac = Self.mac()
        mac.router.appsOnlyIsTheMacs = true
        #expect(mac.down(.control) == [] && mac.down(.command) == [])
        #expect(mac.down(.a) == ["menus a↓"])
        #expect(mac.up(.a) == [] && mac.up(.command) == [] && mac.up(.control) == [], "nothing reaches the guest")

        let pc = Router(style: .pc)
        pc.router.appsOnlyIsTheMacs = true
        #expect(pc.down(.control) == ["control↓"] && pc.down(.command) == [])
        #expect(pc.down(.a) == ["menus a↓"])
        #expect(pc.up(.command) == [], "no Windows key tap")

        let off = Self.mac()
        _ = off.down(.control)
        _ = off.down(.command)
        #expect(off.down(.a) != ["menus a↓"], "only where the view is offered")
    }
}
