import OSMatesDomain
import XCTest

// The creator sheet against the build's daemon (ADR-0047).
final class CreatorUITests: XCTestCase {
    private var app: XCUIApplication!
    private var made: [String] = []

    override func setUp() async throws {
        continueAfterFailure = false
        app = await UITestSupport.launch()
    }

    override func tearDown() async throws {
        for name in made {
            UITestSupport.remove(name)
        }
        await app?.terminate()
    }

    @MainActor
    private func openCreator() {
        XCTAssertTrue(app.buttons["toolbar.newMachine"].waitForExistence(timeout: 10))
        app.typeKey("n", modifierFlags: .command)
        XCTAssertTrue(app.sheets.firstMatch.waitForExistence(timeout: 5))
    }

    @MainActor
    private func choose(_ choice: String) {
        let row = app.sheets.firstMatch.descendants(matching: .any)["creator.choice.\(choice)"]
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.click()
        app.buttons["creator.continue"].click()
        XCTAssertTrue(app.textFields["creator.name"].waitForExistence(timeout: 5))
    }

    @MainActor
    private func name(_ name: String) {
        let field = app.textFields["creator.name"]
        field.click()
        field.typeKey("a", modifierFlags: .command)
        field.typeText(name)
    }

    // Create waits for the space the machine needs, which osmatesd measures.
    @MainActor
    private func create(_ machine: String) {
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 30) { self.app.buttons["creator.create"].isEnabled })
        app.buttons["creator.create"].click()
        XCTAssertTrue(app.row(machine).waitForExistence(timeout: 10))
    }

    // A cloud image this test downloads again, so that the creation is in its download.
    @MainActor
    private func startDownloading() -> String {
        UITestSupport.forget("fedora-44")
        let machine = UITestSupport.uniqueName()
        made.append(machine)
        openCreator()
        choose("fedora-44")
        name(machine)
        create(machine)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 60) { UITestSupport.isDownloading(machine) })
        return machine
    }

    @MainActor
    func testListsEverySystem() throws {
        openCreator()

        for choice in ["debian-13", "ubuntu-26.04", "fedora-44", "macos", "macos-file", "windows"] {
            XCTAssertTrue(app.sheets.firstMatch.descendants(matching: .any)["creator.choice.\(choice)"].exists, choice)
        }
        app.typeKey(.escape, modifierFlags: [])
    }

    @MainActor
    func testShowsProblemsForABadNameAndMismatchedPasswords() throws {
        openCreator()
        choose("macos")

        name("Not A Name")
        XCTAssertTrue(
            app.staticTexts["Use lowercase letters, digits and hyphens, not at the start or the end."].waitForExistence(
                timeout: 2))
        name(UITestSupport.uniqueName())
        app.secureTextFields["creator.password"].click()
        app.secureTextFields["creator.password"].typeText("secret")
        app.secureTextFields["creator.confirmation"].click()
        app.secureTextFields["creator.confirmation"].typeText("secrets")

        XCTAssertTrue(app.staticTexts["The passwords differ."].waitForExistence(timeout: 2))
        XCTAssertFalse(app.buttons["creator.create"].isEnabled)
        app.typeKey(.escape, modifierFlags: [])
    }

    @MainActor
    func testCreatesADebianMachineAndShowsItsProgress() throws {
        let machine = UITestSupport.uniqueName()
        made.append(machine)
        openCreator()
        choose("debian-13")
        name(machine)

        create(machine)

        XCTAssertTrue(UITestSupport.waitUntil(timeout: 600) { UITestSupport.status(of: machine)?.state == .stopped })
    }

    // Stopping a download asks nothing; what it fetched stays in the cache.
    @MainActor
    func testCancelsACreationDuringTheDownload() throws {
        let machine = startDownloading()
        app.row(machine).click()

        app.buttons["creation.stop"].click()

        XCTAssertTrue(UITestSupport.waitUntil(timeout: 30) { !self.app.row(machine).exists })
        XCTAssertTrue((try UITestSupport.listing()).creations.allSatisfy { $0.name != machine })
    }

    @MainActor
    func testQuittingTheAppKeepsTheCreationGoing() throws {
        let machine = startDownloading()

        app.terminate()
        let listing = try UITestSupport.listing()
        XCTAssertTrue(
            listing.creations.contains { $0.name == machine } || listing.machines.contains { $0.status.name == machine }
        )
        app.launch()

        XCTAssertTrue(app.row(machine).waitForExistence(timeout: 10))
    }

    @MainActor
    func testPassesTheAccessibilityAudit() throws {
        openCreator()
        try app.performAccessibilityAudit()
        choose("windows")
        try app.performAccessibilityAudit()
        app.typeKey(.escape, modifierFlags: [])
    }
}
