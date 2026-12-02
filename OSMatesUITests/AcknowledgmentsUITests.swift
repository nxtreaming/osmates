import OSMatesDomain
import XCTest

// Help > Acknowledgments and the About panel's credits, from the build's SPDX document (ADR-0087); Help > Known
// Issues and the About panel's version (ADR-0092). The library is Window > Library, ⌘0 (ADR-0155 point 2).
final class AcknowledgmentsUITests: UITestCase {
    private var app: XCUIApplication!

    override func setUp() async throws {
        app = await UITestSupport.launch()
    }

    override func tearDown() async throws {
        await app?.terminate()
    }

    @MainActor
    func testHelpMenuOffersHelpWelcomeKnownIssuesReportDiagnosticsAndAcknowledgments() {
        let help = app.menuBars.menuBarItems["Help"]
        help.click()
        let items = help.menus.firstMatch.children(matching: .menuItem)
        let titles = (0..<items.count).map { items.element(boundBy: $0).title }

        // A separator is a menu item without a title; Report a Problem… follows Known Issues (ADR-0216), then Collect
        // Diagnostics… (ADR-0100); Welcome to OSMates follows OSMates Help (ADR-0106).
        XCTAssertEqual(
            Array(titles.suffix(8)),
            [
                "OSMates Help", "Welcome to OSMates", "", "Known Issues", "Report a Problem…", "Collect Diagnostics…",
                "", "Acknowledgments",
            ])
        app.typeKey(.escape, modifierFlags: [])
    }

    @MainActor
    func testAcknowledgmentsOpensOneWindow() {
        openAcknowledgments()
        openAcknowledgments()

        XCTAssertEqual(app.windows.containing(.any, identifier: "acknowledgments.list").count, 1)
    }

    @MainActor
    func testWindowMenuListsItAndBringsItForward() {
        let windows = app.windows.containing(.any, identifier: "acknowledgments.list")
        let item = windowMenuItem("Acknowledgments")
        XCTAssertTrue(item.exists, "the Window menu lists \(windowMenuTitles())")
        item.click()
        XCTAssertTrue(windows.firstMatch.waitForExistence(timeout: 10))
        XCTAssertEqual(windows.count, 1)

        windowMenuItem("Library").click()
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 5) { self.app.windows.firstMatch.identifier == "library" },
            "\(app.windows.firstMatch.identifier) is in front")
        let again = windowMenuItem("Acknowledgments")
        XCTAssertTrue(again.exists, "the Window menu lists \(windowMenuTitles())")
        again.click()
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 5) { self.app.windows.firstMatch.identifier == "acknowledgments" },
            "\(app.windows.firstMatch.identifier) is in front")
        XCTAssertEqual(windows.count, 1)
    }

    @MainActor
    func testSidebarHasItsSections() {
        let sidebar = openAcknowledgments().outlines["acknowledgments.list"]

        for section in ["OSMates", "Guest Agents", "Windows Answer Disc", "Downloaded on First Use"] {
            XCTAssertTrue(sidebar.staticTexts[section].exists, section)
        }
        for component in ["OpenSSL libcrypto", "libtpms", "Sparkle", "Rust standard library", "WinFsp", "virtio-win"] {
            XCTAssertTrue(row(component, in: sidebar).exists, "\(component) is not in \(texts(of: sidebar))")
        }
    }

    // WinFsp's exception asks for its notice and a link to its repository in the UI (ADR-0043).
    @MainActor
    func testSearchFindsWinFspWithItsNoticeAndLink() {
        let window = openAcknowledgments()
        let search = window.searchFields.firstMatch
        search.click()
        search.typeText("winfsp")
        row("WinFsp", in: window.outlines["acknowledgments.list"]).click()

        let copyright = window.staticTexts["copyright"]
        XCTAssertTrue(copyright.waitForExistence(timeout: 5))
        XCTAssertEqual(
            UITestSupport.text(of: copyright), "WinFsp - Windows File System Proxy, Copyright (C) Bill Zissimopoulos")
        let website = window.links["website"]
        XCTAssertEqual(UITestSupport.text(of: website), "github.com/winfsp/winfsp")
        for element in [copyright, website] {
            XCTAssertTrue(
                window.frame.contains(element.frame), "\(element.frame) is not inside the window at \(window.frame)")
        }
        let notice = window.textViews["notice"]
        XCTAssertTrue(notice.waitForExistence(timeout: 10))
        XCTAssertTrue((notice.value as? String)?.contains("As a special exception to GPLv3") == true)
    }

    // Each word in any field, in any order; Find (⌘F) goes to the search field.
    @MainActor
    func testFindSearchesWordByWord() {
        let window = openAcknowledgments()
        app.typeKey("f", modifierFlags: .command)
        app.typeText("zissimopoulos winfsp")

        let sidebar = window.outlines["acknowledgments.list"]
        XCTAssertTrue(row("WinFsp", in: sidebar).waitForExistence(timeout: 5), "\(texts(of: sidebar))")
        XCTAssertFalse(row("Sparkle", in: sidebar).exists)
        XCTAssertTrue(sidebar.staticTexts["Windows Answer Disc"].exists)
    }

    // The facts are a form's rows, each selectable, above the notice.
    @MainActor
    func testTheDetailIsAFormAboveTheNotice() throws {
        let window = openAcknowledgments()
        let search = window.searchFields.firstMatch
        search.click()
        search.typeText("sparkle")
        row("Sparkle", in: window.outlines["acknowledgments.list"]).click()

        for label in ["Version", "License", "Copyright", "Used In"] {
            XCTAssertTrue(window.staticTexts[label].waitForExistence(timeout: 5), label)
        }
        XCTAssertTrue(window.staticTexts["license"].exists)
        let notice = window.textViews["notice"]
        XCTAssertTrue(notice.waitForExistence(timeout: 10))
        XCTAssertTrue(notice.frame.minY >= window.staticTexts["license"].frame.maxY, "the notice is under the facts")
        try UITestSupport.audit(app, window: window)
    }

    @MainActor
    func testEmptySearchShowsNoResults() {
        let window = openAcknowledgments()
        let search = window.searchFields.firstMatch
        search.click()
        search.typeText("no such component")

        XCTAssertTrue(
            window.staticTexts.matching(UITestSupport.texts("BEGINSWITH", "No Results")).firstMatch
                .waitForExistence(timeout: 5))
        XCTAssertFalse(window.outlines["acknowledgments.list"].staticTexts["OSMates"].exists)
    }

    @MainActor
    func testAboutPanelShowsCopyrightAndCredits() {
        let menu = app.menuBars.menuBarItems["OSMates"]
        menu.click()
        menu.menuItems["About OSMates"].click()

        let copyright = app.staticTexts["Copyright © 2026 TablePro. Released under the MIT License."]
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
        XCTAssertFalse(app.staticTexts.matching(UITestSupport.texts("CONTAINS", "(\(version))")).firstMatch.exists)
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
    private func windowMenuItem(_ title: String) -> XCUIElement {
        let menu = app.menuBars.menuBarItems["Window"]
        menu.click()
        return menu.menuItems[title]
    }

    @MainActor
    private func windowMenuTitles() -> [String] {
        let items = app.menuBars.menuBarItems["Window"].menus.firstMatch.children(matching: .menuItem)
        return items.allElementsBoundByIndex.map(\.title)
    }

    // A component's row, which reads its name and version as one.
    @MainActor
    private func row(_ component: String, in sidebar: XCUIElement) -> XCUIElement {
        sidebar.descendants(matching: .any).matching(UITestSupport.named(component)).firstMatch
    }

    @MainActor
    private func texts(of sidebar: XCUIElement) -> String {
        guard let snapshot = try? sidebar.snapshot() else { return "no sidebar" }
        func strings(_ element: any XCUIElementSnapshot) -> [String] {
            [UITestSupport.text(of: element)].filter { !$0.isEmpty } + element.children.flatMap(strings)
        }
        return strings(snapshot).prefix(16).joined(separator: " | ")
    }
}
