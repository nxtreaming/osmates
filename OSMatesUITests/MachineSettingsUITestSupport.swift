import OSMatesDomain
import XCTest

enum MachineSettingsUITestSupport {
    // The machine's row selected, then Machine > Machine Settings…
    @MainActor
    static func open(_ name: String, in app: XCUIApplication) -> XCUIElement {
        let row = app.row(name)
        XCTAssertTrue(row.waitForExistence(timeout: 10), name)
        row.click()
        app.menuBars.menuBarItems["Machine"].click()
        app.menuItems["Machine Settings…"].click()
        let window = UITestSupport.machineSettingsWindow(in: app)
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        return window
    }

    // A new machine, started when asked, with its Settings window on `pane`; the test deletes it.
    @MainActor
    static func open(
        _ pane: String, of name: String, running: Bool = false, in app: XCUIApplication
    ) throws -> XCUIElement {
        try UITestSupport.createMachine(name)
        if running {
            try UITestSupport.osmates("vm", "start", name, "--wait", "agent")
        }
        let window = open(name, in: app)
        window.pane(pane).click()
        return window
    }

    // A pane's control below the fold is scrolled into view first.
    @MainActor
    static func click(_ element: XCUIElement, in window: XCUIElement) {
        UITestSupport.reveal(element, in: window)
        element.click()
    }

    @MainActor
    static func egress(of name: String) throws -> EgressStatus {
        try JSONDecoder().decode(
            EgressStatus.self, from: Data(UITestSupport.osmates("vm", "egress", name, "--json").utf8))
    }

    @MainActor
    static func element(_ identifier: String, in window: XCUIElement) -> XCUIElement {
        window.descendants(matching: .any)[identifier].firstMatch
    }

    @MainActor
    static func configuration(of name: String) throws -> MachineConfiguration? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(
            MachineInfo.self, from: Data(UITestSupport.osmates("vm", "info", name, "--json").utf8)
        )
        .configuration
    }

    // A clone of the stopped machine the variable names, muted and without the microphone; the test deletes it.
    @MainActor
    static func clone(_ variable: String, _ purpose: String, as name: String) throws {
        let source = ProcessInfo.processInfo.environment[variable] ?? ""
        try XCTSkipIf(source.isEmpty, "\(variable) names \(purpose)")
        try UITestSupport.osmates("vm", "clone", source, name)
        try UITestSupport.osmates("vm", "set", name, "--mute", "--no-microphone")
    }

    // The Sound pane's Mute and Microphone, each clicked once, reach the machine, and its footer says when they apply.
    @MainActor
    static func togglesSound(of name: String, in window: XCUIElement, applies: String) throws {
        window.pane("Sound").click()
        let mute = element("settings.mute", in: window)
        XCTAssertTrue(mute.waitForExistence(timeout: 5))
        XCTAssertEqual(UITestSupport.text(of: window.staticTexts["settings.soundApplies"]), applies)

        UITestSupport.reveal(mute, in: window)
        mute.click()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { (try? configuration(of: name))??.sound?.muted == false })
        let microphone = element("settings.microphone", in: window)
        UITestSupport.reveal(microphone, in: window)
        microphone.click()
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) { (try? configuration(of: name))??.sound?.microphone == true })
        XCTAssertEqual(try configuration(of: name)?.sound, SoundSettings(muted: false, microphone: true))
    }

    // A ResourceField's text, typed whole and committed with Return.
    @MainActor
    static func type(_ text: String, into field: XCUIElement, in window: XCUIElement) {
        UITestSupport.reveal(field, in: window)
        field.click()
        field.typeKey("a", modifierFlags: .command)
        field.typeText(text)
        field.typeKey(.return, modifierFlags: [])
    }
}
