import XCTest

enum CreatorUITestSupport {
    @MainActor
    static func open(_ app: XCUIApplication) {
        XCTAssertTrue(app.buttons["toolbar.newMachine"].waitForExistence(timeout: 10))
        app.typeKey("n", modifierFlags: .command)
        XCTAssertTrue(app.sheets.firstMatch.waitForExistence(timeout: 5))
    }

    @MainActor
    static func element(_ identifier: String, in app: XCUIApplication) -> XCUIElement {
        app.sheets.firstMatch.descendants(matching: .any)[identifier].firstMatch
    }

    // The choice's row, then Continue; the form shows its Name field.
    @MainActor
    static func choose(_ choice: String, in app: XCUIApplication) {
        let row = element("creator.choice.\(choice)", in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 5), choice)
        UITestSupport.reveal(row, in: app.sheets.firstMatch)
        row.click()
        app.buttons["creator.continue"].click()
        XCTAssertTrue(app.textFields["creator.name"].waitForExistence(timeout: 5))
    }

    @MainActor
    static func name(_ name: String, in app: XCUIApplication) {
        type(name, into: app.textFields["creator.name"], in: app)
    }

    @MainActor
    static func type(_ text: String, into field: XCUIElement, in app: XCUIApplication) {
        UITestSupport.reveal(field, in: app.sheets.firstMatch)
        field.click()
        field.typeKey("a", modifierFlags: .command)
        field.typeText(text)
    }

    @MainActor
    static func password(_ password: String, in app: XCUIApplication) {
        for field in ["creator.password", "creator.confirmation"] {
            let secure = app.secureTextFields[field]
            UITestSupport.reveal(secure, in: app.sheets.firstMatch)
            secure.click()
            secure.typeText(password)
        }
    }

    // Create waits for the space osmatesd measures.
    @MainActor
    static func create(_ machine: String, in app: XCUIApplication, timeout: TimeInterval = 30) {
        let create = app.buttons["creator.create"]
        XCTAssertTrue(UITestSupport.waitUntil(timeout: timeout) { create.isEnabled })
        create.click()
        XCTAssertTrue(app.row(machine).waitForExistence(timeout: 10))
        XCTAssertTrue(app.sheets.firstMatch.waitForNonExistence(timeout: 10))
    }

    @MainActor
    static func problem(_ words: String, in app: XCUIApplication) -> XCUIElement {
        app.sheets.firstMatch.staticTexts[words]
    }

    // The build's osmatesd, which `osmates status` names as the app does.
    static func daemonProcess() throws -> pid_t {
        let status = try UITestSupport.osmates("status")
        return try XCTUnwrap(status.firstMatch(of: /pid (\d+)/).flatMap { pid_t($0.output.1) }, status)
    }
}
