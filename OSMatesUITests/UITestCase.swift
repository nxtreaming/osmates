import XCTest

// continueAfterFailure off deadlocks async @MainActor code, so only sync bodies get it (ADR-0047 point 16).
class UITestCase: XCTestCase {
    static let debugOverrides = [
        (domain: "com.osmates.OSMates.Daemon", key: "TestRoomToRun"),
        (domain: "com.osmates.OSMates.Worker", key: "TestVolumeReserve"),
        (domain: "com.osmates.OSMates.Worker", key: "TestHostSleep"),
    ]

    override func setUpWithError() throws {
        try super.setUpWithError()
        removeLeftoverOverrides()
        addTeardownBlock { @MainActor in UITestSupport.restorePasteboard() }
        // Settings saves the pane a test clicks, in the person's defaults.
        restoresDefault(UITestSupport.appDomain, "SettingsPane")
        continueAfterFailure = false
    }

    // XCTest runs an async setUp before setUpWithError, so one that starts a machine calls this first.
    func removeLeftoverOverrides() {
        for (domain, key) in Self.debugOverrides where UITestSupport.SavedDefault(domain: domain, key: key).exists {
            UITestSupport.SavedDefault.remove(domain: domain, key: key)
            record(
                XCTIssue(
                    type: .system,
                    compactDescription: "An earlier test left \(domain) \(key) set; it is removed before this test."))
        }
    }

    override func tearDownWithError() throws {
        continueAfterFailure = true
        try super.tearDownWithError()
    }

    // Registered before the change, never a defer, which a failure that stops the test passes over.
    func restoresDefault(_ domain: String, _ key: String) {
        let saved = UITestSupport.SavedDefault(domain: domain, key: key)
        addTeardownBlock { saved.restore() }
    }
}
