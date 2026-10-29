import OSMatesPresentation
import XCTest

// Help > Acknowledgments and the About panel's credits, from the build's SPDX document (ADR-0087); Help > Known
// Issues and the About panel's version (ADR-0092).
final class AcknowledgmentsUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() async throws {
        continueAfterFailure = false
        app = await UITestSupport.launch()
    }

    override func tearDown() async throws {
        await app?.terminate()
    }

    @MainActor
    func testHelpMenuOffersHelpWelcomeKnownIssuesDiagnosticsAndAcknowledgments() {
        let help = app.menuBars.menuBarItems["Help"]
        help.click()
        let items = help.menus.firstMatch.children(matching: .menuItem)
        let titles = (0..<items.count).map { items.element(boundBy: $0).title }

        // A separator is a menu item without a title; Collect Diagnostics… follows Known Issues (ADR-0100), Welcome to
        // OSMates follows OSMates Help (ADR-0106).
        XCTAssertEqual(
            Array(titles.suffix(7)),
            ["OSMates Help", "Welcome to OSMates", "", "Known Issues", "Collect Diagnostics…", "", "Acknowledgments"])
        app.typeKey(.escape, modifierFlags: [])
    }

    @MainActor
    func testAcknowledgmentsOpensOneWindow() {
        openAcknowledgments()
        openAcknowledgments()

        XCTAssertEqual(app.windows.containing(.any, identifier: "acknowledgments.list").count, 1)
    }

    @MainActor
    func testWindowMenuListsItOnlyWhileOpen() {
        XCTAssertFalse(windowMenuItem().exists)
        app.typeKey(.escape, modifierFlags: [])

        let window = openAcknowledgments()
        XCTAssertTrue(windowMenuItem().exists)
        app.typeKey(.escape, modifierFlags: [])

        window.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(window.waitForNonExistence(timeout: 5))
        XCTAssertFalse(windowMenuItem().exists)
        app.typeKey(.escape, modifierFlags: [])
    }

    @MainActor
    func testSidebarHasItsSections() {
        let sidebar = openAcknowledgments().outlines["acknowledgments.list"]

        for section in ["OSMates", "Guest Agents", "Windows Answer Disc", "Downloaded on First Use"] {
            XCTAssertTrue(sidebar.staticTexts[section].exists, section)
        }
        for component in ["OpenSSL libcrypto", "libtpms", "Sparkle", "Rust standard library", "WinFsp", "virtio-win"] {
            XCTAssertTrue(sidebar.staticTexts[component].exists, component)
        }
    }

    // WinFsp's exception asks for its notice and a link to its repository in the UI (ADR-0043).
    @MainActor
    func testSearchFindsWinFspWithItsNoticeAndLink() {
        let window = openAcknowledgments()
        let search = window.searchFields.firstMatch
        search.click()
        search.typeText("winfsp")
        window.outlines["acknowledgments.list"].staticTexts["WinFsp"].click()

        let copyright = window.staticTexts["copyright"]
        XCTAssertTrue(copyright.waitForExistence(timeout: 5))
        XCTAssertEqual(copyright.label, "WinFsp - Windows File System Proxy, Copyright (C) Bill Zissimopoulos")
        XCTAssertEqual(window.links["website"].label, "github.com/winfsp/winfsp")
        let notice = window.textViews["notice"]
        XCTAssertTrue(notice.waitForExistence(timeout: 10))
        XCTAssertTrue((notice.value as? String)?.contains("As a special exception to GPLv3") == true)
    }

    @MainActor
    func testEmptySearchShowsNoResults() {
        let window = openAcknowledgments()
        let search = window.searchFields.firstMatch
        search.click()
        search.typeText("no such component")

        XCTAssertTrue(
            window.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'No Results'")).firstMatch
                .waitForExistence(timeout: 5))
        XCTAssertFalse(window.outlines["acknowledgments.list"].staticTexts["OSMates"].exists)
    }

    @MainActor
    func testAboutPanelShowsCopyrightAndCredits() {
        let menu = app.menuBars.menuBarItems["OSMates"]
        menu.click()
        menu.menuItems["About OSMates"].click()

        let copyright = app.staticTexts["Copyright © 2026 Ngo Quoc Dat. Released under the MIT License."]
        XCTAssertTrue(copyright.waitForExistence(timeout: 5))
        let credits = app.textViews.matching(NSPredicate(format: "value CONTAINS 'Help > Acknowledgments'")).firstMatch
        XCTAssertTrue(credits.exists)
        app.typeKey("w", modifierFlags: .command)
    }

    // The build number equals the version, so the panel shows the version once.
    @MainActor
    func testAboutPanelSaysBeta() throws {
        let version = try XCTUnwrap(UITestSupport.appBundle).releaseVersion
        let menu = app.menuBars.menuBarItems["OSMates"]
        menu.click()
        menu.menuItems["About OSMates"].click()

        XCTAssertTrue(app.staticTexts[try UITestSupport.aboutVersion()].waitForExistence(timeout: 5))
        XCTAssertFalse(
            app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "(\(version))")).firstMatch.exists)
        app.typeKey("w", modifierFlags: .command)
    }

    @MainActor
    @discardableResult
    private func openAcknowledgments() -> XCUIElement {
        let help = app.menuBars.menuBarItems["Help"]
        help.click()
        help.menuItems["Acknowledgments"].click()
        let window = app.windows.containing(.any, identifier: "acknowledgments.list").firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        return window
    }

    @MainActor
    private func windowMenuItem() -> XCUIElement {
        let menu = app.menuBars.menuBarItems["Window"]
        menu.click()
        return menu.menuItems["Acknowledgments"]
    }
}
