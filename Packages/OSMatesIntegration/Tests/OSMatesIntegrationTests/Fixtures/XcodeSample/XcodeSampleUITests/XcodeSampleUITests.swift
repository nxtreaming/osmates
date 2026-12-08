import XCTest

// The label after one tap; TEST_RUNNER_EXPECTED_STATUS given to xcodebuild expects another, so a run can fail on purpose.
final class XcodeSampleUITests: XCTestCase {
    @MainActor
    func testTappingTheButtonChangesTheStatus() throws {
        let app = XCUIApplication()
        app.launch()
        let status = app.staticTexts["status"]
        XCTAssertTrue(status.waitForExistence(timeout: 60))
        XCTAssertEqual(status.label, "Not tapped")
        app.buttons["tap"].tap()
        let expected = ProcessInfo.processInfo.environment["EXPECTED_STATUS"] ?? "Tapped 1"
        XCTAssertEqual(status.label, expected)
    }
}
