import XCTest

// The way a person without a Mac takes, and App Review: from the first page through the demo.
final class DemoTests: XCTestCase {
    override func setUp() async throws { continueAfterFailure = false }

    @MainActor func testTheDemoOpensAMachineAndLeaves() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-scene", "empty"]
        app.launch()
        app.buttons["Try the Demo"].firstMatch.tap()
        let machine = app.staticTexts["ubuntu-dev"].firstMatch
        XCTAssertTrue(machine.waitForExistence(timeout: 20))
        machine.tap()
        XCTAssertTrue(app.staticTexts["Status, Running"].firstMatch.waitForExistence(timeout: 20))
        try useTheScreen(of: app)
        let system = app.staticTexts["Operating System, Ubuntu 26.04 LTS"].firstMatch
        // A form makes only the rows near the screen.
        if !system.exists { app.swipeUp() }
        XCTAssertTrue(system.waitForExistence(timeout: 20))
        // An iPhone shows one column at a time.
        if !app.buttons["Leave Demo"].firstMatch.isHittable { app.buttons["BackButton"].firstMatch.tap() }
        app.buttons["Leave Demo"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Try the Demo"].firstMatch.waitForExistence(timeout: 20))
    }

    // Watches the agent, takes control, opens the keyboard and gives control back.
    @MainActor private func useTheScreen(of app: XCUIApplication) throws {
        app.buttons["Open Screen"].firstMatch.tap()
        let screen = app.descendants(matching: .any)["Screen of “ubuntu-dev”"].firstMatch
        XCTAssertTrue(screen.waitForExistence(timeout: 20))
        XCTAssertFalse(app.buttons["Keyboard"].exists)
        let take = app.buttons["Take Control"].firstMatch
        XCTAssertTrue(take.waitForExistence(timeout: 20))
        take.tap()
        let keyboard = app.buttons["Keyboard"].firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 20))
        XCTAssertEqual(screen.value as? String, "You’re in control")
        keyboard.tap()
        XCTAssertTrue(app.buttons["Escape"].firstMatch.waitForExistence(timeout: 20))
        app.buttons["Hide Keyboard"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Escape"].firstMatch.waitForNonExistence(timeout: 20))
        app.buttons["Return Control"].firstMatch.tap()
        XCTAssertTrue(take.waitForExistence(timeout: 20))
        XCTAssertFalse(keyboard.exists)
        if app.buttons["Close"].firstMatch.exists {
            app.buttons["Close"].firstMatch.tap()
        } else {
            app.buttons["BackButton"].firstMatch.tap()
        }
        XCTAssertTrue(app.buttons["Open Screen"].firstMatch.waitForExistence(timeout: 20))
    }

    // In parts, as one test has ten minutes and CI takes eight seconds for a page.
    @MainActor func testThePagesOfMacsPassTheAccessibilityAudit() throws {
        try audit([
            "empty", "demo", "connecting", "stale", "addMac", "address", "digitsFromAddress", "pairingOtherComputer",
            "settings", "macSettings", "license", "about", "watchNoApp", "watchNotOpened", "watchReady", "watchMacAway",
        ])
    }

    @MainActor func testThePagesOfMachinesPassTheAccessibilityAudit() throws {
        try audit([
            "machine", "machineSecure", "machineUnreachable", "machineGone", "creating", "creationStopped",
            "newMachine", "cloneMachine", "machineBusy", "machineFailed", "snapshots", "takeSnapshot", "snapshot",
            "activity", "machineSettings", "machineSettingsOff", "growDisk",
        ])
    }

    @MainActor func testThePagesInsideAMachinePassTheAccessibilityAudit() throws {
        try audit([
            "screen", "screenControl", "screenTyping", "screenStalledTyping", "screenHidden", "screenLocked",
            "screenOff", "files", "filesEmpty", "filesNoAgent", "filesSending", "filesTransferFailed", "filesArrived",
            "terminal", "terminalConnecting", "terminalFailed", "terminalNewKeys", "terminalLost",
        ])
    }

    @MainActor func testThePagesOfAgentsPassTheAccessibilityAudit() throws {
        try audit([
            "questions", "questionsEmpty", "questionsOffer", "questionsEarlier", "questionsUnreachable",
            "questionUseMachine", "questionFolder", "questionForwardPort", "questionLaterKind", "questionNotSent",
            "questionSent", "questionAllowedElsewhere", "questionNotFound", "screenQuestion", "notificationsOn",
            "notificationsDenied", "notificationsNotInBuild", "notificationsNotTurnedOn", "notificationsMacNotTold",
            "recordings", "recordingsEmpty", "recordingsOff", "recording", "recordingPictures", "recordingLost",
        ])
    }

    @MainActor private func audit(_ scenes: [String]) throws {
        // One page that fails hides none of the others.
        continueAfterFailure = true
        let halfHighSheets = [
            "cloneMachine": "Clone Machine", "takeSnapshot": "Take Snapshot", "growDisk": "Make Disk Larger",
        ]
        // A row ends half under the tab bar, and the audit takes its blurred text for one without an element.
        let blurred: Set = ["questionsEarlier", "recordingLost"]
        // The audit looks for text in the picture, and also finds the page behind a sheet, which VoiceOver can't reach.
        // A sheet covers that page on an iPhone, never on an iPad.
        let sheets: Set = ["newMachine", "address"]
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        for scene in scenes {
            try XCTContext.runActivity(named: scene) { _ in
                let app = XCUIApplication()
                // On a slow Mac the audit would else measure a page that still slides in.
                app.launchArguments = ["-scene", scene, "-still"]
                app.launch()
                XCTAssertTrue(app.wait(for: .runningForeground, timeout: 20))
                XCTAssertTrue(app.navigationBars.firstMatch.waitForExistence(timeout: 20))
                if !isPad, let title = halfHighSheets[scene] {
                    XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 20))
                    let grabber = app.navigationBars[title].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0))
                    let top = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.02))
                    grabber.press(forDuration: 0.1, thenDragTo: top)
                }
                // The audits of contrast and text sizes also fail the system's own colors, toolbars and empty states.
                var audits: XCUIAccessibilityAuditType = [.hitRegion, .sufficientElementDescription, .trait]
                if isPad ? !sheets.contains(scene) && halfHighSheets[scene] == nil : !blurred.contains(scene) {
                    audits.insert(.elementDetection)
                }
                try app.performAccessibilityAudit(for: audits)
            }
        }
    }
}
