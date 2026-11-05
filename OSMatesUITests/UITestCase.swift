import XCTest

// continueAfterFailure off deadlocks async @MainActor code, so only sync bodies get it (ADR-0047 point 16).
class UITestCase: XCTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        continueAfterFailure = false
    }

    override func tearDownWithError() throws {
        continueAfterFailure = true
        try super.tearDownWithError()
    }
}
