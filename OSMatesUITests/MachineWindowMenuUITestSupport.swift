import AppKit
import OSMatesDomain
import XCTest

// The machine window's menus as part 15 split them: the machine's actions in Machine, the person's input, discs,
// clipboard, sound and network in I/O (ADR-0048).
extension MachineWindowUITestCase {
    func openIOMenu() -> XCUIElement {
        let menu = worker.menuBars.menuBarItems["I/O"]
        menu.click()
        return menu
    }

    func chooseIOMenu(_ title: String) {
        openIOMenu().menuItems[title].click()
    }

    // An item of an I/O submenu: Send Keys, Keyboard Shortcuts, Clipboard, Sound, Disc or Network Access.
    func ioSubmenu(_ submenu: String) -> XCUIElement {
        let menu = openIOMenu()
        menu.menuItems[submenu].hover()
        return menu
    }

    // The titles of the Machine menu's items in order, separators left out.
    func machineMenuTitles() -> [String] {
        let menu = openMachineMenu()
        let titles = menu.menuItems.allElementsBoundByIndex.map(\.title).filter { !$0.isEmpty }
        worker.typeKey(.escape, modifierFlags: [])
        return titles
    }

    func expectMachineItem(
        _ title: String, enabled: Bool, file: StaticString = #filePath, line: UInt = #line
    ) {
        let item = worker.menuBars.menuBarItems["Machine"].menuItems[title]
        XCTAssertTrue(item.exists, "Machine > \(title)", file: file, line: line)
        XCTAssertEqual(item.isEnabled, enabled, "Machine > \(title)", file: file, line: line)
    }
}

// What `osmates vm egress --json` says of a machine's network access (ADR-0086).
enum EgressReading {
    @MainActor
    static func status(of machine: String) throws -> EgressStatus {
        try JSONDecoder().decode(
            EgressStatus.self, from: Data(UITestSupport.osmates("vm", "egress", machine, "--json").utf8))
    }
}
