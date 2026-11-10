import XCTest

enum SettingsUITestSupport {
    static let panes = ["General", "Account", "Agents", "Command Line", "Remote", "Updates", "Privacy"]

    // ⌘, then the pane's toolbar button; the window is the one that holds the toolbar.
    @MainActor
    @discardableResult
    static func open(_ pane: String, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line)
        -> XCUIElement
    {
        app.typeKey(",", modifierFlags: .command)
        let button = app.toolbars.buttons[pane]
        XCTAssertTrue(button.waitForExistence(timeout: 10), "Settings shows \(pane)", file: file, line: line)
        button.click()
        return window(of: app)
    }

    @MainActor
    static func window(of app: XCUIApplication) -> XCUIElement {
        app.windows.containing(.button, identifier: "General").firstMatch
    }

    @MainActor
    static func element(_ identifier: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)[identifier].firstMatch
    }

    // Scrolled into view first: XCTest probes points around a control out of view for a minute each.
    @MainActor
    static func click(_ identifier: String, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line)
    {
        let control = element(identifier, in: app)
        XCTAssertTrue(control.waitForExistence(timeout: 10), identifier, file: file, line: line)
        UITestSupport.reveal(control, in: window(of: app), file: file, line: line)
        control.click()
    }

    // A confirmation dialog shows as a sheet on the Settings window.
    @MainActor
    static func confirm(_ button: String, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let choice = app.sheets.buttons[button].firstMatch
        XCTAssertTrue(choice.waitForExistence(timeout: 10), "the dialog offers \(button)", file: file, line: line)
        choice.click()
    }
}
