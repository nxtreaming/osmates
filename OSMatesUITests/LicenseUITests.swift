import CoreFoundation
import OSMatesDomain
import XCTest

// The app's License and Settings tab defaults, which each test sets and puts back; tests skip on a Mac whose profile
// sets the license (ADR-0095).
enum LicenseDefaults {
    static let domain = "com.osmates.OSMates"
    static let key = "License"
    // An earlier test or run can leave the tab at License.
    static let paneKey = "SettingsPane"
    static let tool = URL(filePath: "/usr/bin/defaults")

    static var isManaged: Bool {
        CFPreferencesAppValueIsForced(key as CFString, domain as CFString)
    }

    static func read(_ key: String = Self.key) -> String? {
        (try? UITestSupport.run(tool, ["read", domain, key]))?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func set(_ value: String?, for key: String = Self.key) {
        if let value {
            _ = try? UITestSupport.run(tool, ["write", domain, key, "-string", value])
        } else {
            _ = try? UITestSupport.run(tool, ["delete", domain, key])
        }
    }
}

// A license file opened from Finder lands in Settings > License, which shows it and nothing else changes (ADR-0095
// points 7 and 8). The fixtures are the issuer's golden files, signed with the key Debug builds trust.
final class LicenseUITests: XCTestCase {
    private var app: XCUIApplication!
    private var earlier: String?
    private var earlierPane: String?

    override func setUp() async throws {
        continueAfterFailure = false
        try XCTSkipIf(LicenseDefaults.isManaged, "A configuration profile sets the License key on this Mac.")
        earlier = LicenseDefaults.read()
        earlierPane = LicenseDefaults.read(LicenseDefaults.paneKey)
        LicenseDefaults.set(nil)
        LicenseDefaults.set("general", for: LicenseDefaults.paneKey)
        app = await MainActor.run { XCUIApplication() }
    }

    override func tearDown() async throws {
        await app?.terminate()
        if app != nil {
            LicenseDefaults.set(earlier)
            LicenseDefaults.set(earlierPane, for: LicenseDefaults.paneKey)
        }
    }

    // The synchronized folder copies Fixtures' files to the bundle's Resources.
    private func fixture(_ name: String) throws -> URL {
        try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: LicenseFile.pathExtension))
    }

    private func token(_ name: String) throws -> String {
        try String(contentsOf: fixture(name), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func date(_ claim: String, of name: String) throws -> String {
        let payload = try XCTUnwrap(token(name).split(separator: ".").dropFirst().first)
        let claims = try XCTUnwrap(
            JSONSerialization.jsonObject(with: XCTUnwrap(Base64URL.decode(payload))) as? [String: Any])
        let seconds = try XCTUnwrap(claims[claim] as? Int)
        return Date(timeIntervalSince1970: TimeInterval(seconds)).formatted(.dateTime.day().month(.wide).year())
    }

    @MainActor
    private func element(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any)[identifier].firstMatch
    }

    @MainActor
    private var libraryWindows: Int {
        app.windows.matching(NSPredicate(format: "title == %@", "OSMates")).count
    }

    @MainActor
    private func openLicensePane() {
        app.typeKey(",", modifierFlags: .command)
        let tab = app.toolbars.buttons["License"]
        XCTAssertTrue(tab.waitForExistence(timeout: 10))
        tab.click()
    }

    @MainActor
    private func expectPaidFixture() throws {
        let licensee = element("settings.license.licensee")
        XCTAssertTrue(licensee.waitForExistence(timeout: 30))
        XCTAssertEqual(licensee.value as? String, "Acme Test")
        XCTAssertEqual(element("settings.license.people").value as? String, "3")
        XCTAssertEqual(
            element("settings.license.paidThrough").value as? String, try date("period_end", of: "golden-paid"))
        XCTAssertEqual(element("settings.license.validUntil").value as? String, try date("exp", of: "golden-paid"))
        XCTAssertEqual(LicenseDefaults.read(), try token("golden-paid"))
    }

    @MainActor
    func testOpeningAFileColdLaunchesIntoTheLicenseTab() throws {
        app.open(try fixture("golden-paid"))

        try expectPaidFixture()
        XCTAssertEqual(libraryWindows, 1)
    }

    @MainActor
    func testOpeningAFileWhileRunningShowsItInSettings() throws {
        app.launch()
        XCTAssertTrue(app.windows["OSMates"].waitForExistence(timeout: 30))
        openLicensePane()
        XCTAssertTrue(element("settings.license.none").waitForExistence(timeout: 5))
        app.toolbars.buttons["General"].click()

        app.open(try fixture("golden-paid"))

        try expectPaidFixture()
        XCTAssertEqual(libraryWindows, 1)
    }

    // `osmates license install` in Terminal, then back to the app.
    @MainActor
    func testAFileTheCLIInstalledShowsOnceTheAppIsActiveAgain() throws {
        app.launch()
        openLicensePane()
        XCTAssertTrue(element("settings.license.none").waitForExistence(timeout: 10))
        let finder = XCUIApplication(bundleIdentifier: "com.apple.finder")
        finder.activate()
        XCTAssertTrue(finder.wait(for: .runningForeground, timeout: 5))

        LicenseDefaults.set(try token("golden-paid"))
        app.activate()

        try expectPaidFixture()
    }

    @MainActor
    func testRemoveAsksThenClearsTheLicense() throws {
        LicenseDefaults.set(try token("golden-paid"))
        app.launch()
        openLicensePane()
        XCTAssertTrue(element("settings.license.licensee").waitForExistence(timeout: 10))

        element("settings.license.remove").click()
        let cancel = app.buttons["Cancel"].firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout: 5))
        cancel.click()
        XCTAssertEqual(LicenseDefaults.read(), try token("golden-paid"))

        element("settings.license.remove").click()
        let remove = app.buttons["Remove"].firstMatch
        XCTAssertTrue(remove.waitForExistence(timeout: 5))
        remove.click()

        XCTAssertTrue(element("settings.license.none").waitForExistence(timeout: 5))
        XCTAssertNil(LicenseDefaults.read())
        XCTAssertFalse(element("settings.license.remove").isEnabled)
    }

    // An ended file is a date in Settings and nothing anywhere else.
    @MainActor
    func testAnEndedLicenseChangesNothingElse() throws {
        LicenseDefaults.set(try token("golden-ended"))
        app.launch()
        let library = app.windows["OSMates"]
        XCTAssertTrue(library.waitForExistence(timeout: 30))
        Thread.sleep(forTimeInterval: 2)
        XCTAssertEqual(library.sheets.count, 0)
        XCTAssertEqual(app.dialogs.count, 0)
        XCTAssertEqual(libraryWindows, 1)

        openLicensePane()

        let ended = element("settings.license.ended")
        XCTAssertTrue(ended.waitForExistence(timeout: 10))
        XCTAssertEqual(ended.value as? String, try date("exp", of: "golden-ended"))
        XCTAssertFalse(element("settings.license.paidThrough").exists)
        XCTAssertFalse(element("settings.license.problem").exists)
        XCTAssertTrue(element("settings.license.add").isEnabled)
    }

    @MainActor
    func testLicensePanePassesTheAccessibilityAudit() throws {
        LicenseDefaults.set(try token("golden-paid"))
        app.launch()
        openLicensePane()
        XCTAssertTrue(element("settings.license.licensee").waitForExistence(timeout: 10))

        try app.performAccessibilityAudit()
    }
}
