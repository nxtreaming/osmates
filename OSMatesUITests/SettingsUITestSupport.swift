import XCTest

enum SettingsUITestSupport {
    static let panes = ["General", "Account", "Agents", "Command Line", "Remote", "Storage", "Updates", "Privacy"]

    // ⌘, then the pane's row in the sidebar.
    @MainActor
    @discardableResult
    static func open(_ pane: String, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line)
        -> XCUIElement
    {
        app.typeKey(",", modifierFlags: .command)
        let row = self.row(pane, in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 10), "Settings shows \(pane)", file: file, line: line)
        row.click()
        return window(of: app)
    }

    @MainActor
    static func sidebar(of app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)["settings.sidebar"].firstMatch
    }

    @MainActor
    static func row(_ pane: String, in app: XCUIApplication) -> XCUIElement {
        sidebar(of: app).staticTexts[pane].firstMatch
    }

    @MainActor
    static func window(of app: XCUIApplication) -> XCUIElement {
        app.windows.containing(.any, identifier: "settings.sidebar").firstMatch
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
