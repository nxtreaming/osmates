import Foundation
import XCTest

// Settings > Privacy and Show Reports with osmates.com in a folder: TestReportsFolder takes each post into `posted/`,
// holds the outbox and puts the switches in a defaults suite named for the folder, so no test touches the person's
// Reports folder or switches (ADR-0126). The crash reports are planted.ips written at run time, one dated a day ago and one an
// hour ahead, at the version of this test bundle, which shares MARKETING_VERSION with the app.
final class ReportsUITests: XCTestCase {
    static let template = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Packages/OSMatesKit/Tests/OSMatesDomainTests/Fixtures/Reports/planted.ips")
    static let domain = "com.osmates.OSMates"
    static let tool = URL(filePath: "/usr/bin/defaults")
    static let earlier = "11111111-0000-4000-8000-0000000000E1"
    static let later = "22222222-0000-4000-8000-0000000000A2"
    static let planted = ["janeappleseed", "Jane Appleseed", "Acme Build Box", "acme-build-box", "203.0.113.77"]

    private var app: XCUIApplication!
    private var folder: URL!
    private var savedPane: String?

    // TestReports' suite for the folder.
    private var suite: String { "com.osmates.tests.\(folder.lastPathComponent)" }

    override func setUp() async throws {
        continueAfterFailure = false
        try XCTSkipIf(
            CFPreferencesAppValueIsForced("AllowsReports" as CFString, Self.domain as CFString),
            "A configuration profile sets AllowsReports on this Mac.")
        folder = FileManager.default.temporaryDirectory.appending(path: "reports-ui-\(UUID().uuidString)")
        let user = folder.appending(path: "diagnostics/user")
        try FileManager.default.createDirectory(at: user, withIntermediateDirectories: true)
        try Self.writeReport(incident: Self.earlier, at: Date().addingTimeInterval(-86400), into: user)
        try Self.writeReport(incident: Self.later, at: Date().addingTimeInterval(3600), into: user)
        savedPane = Self.read("SettingsPane")
    }

    override func tearDown() async throws {
        await app?.terminate()
        if folder != nil {
            _ = try? UITestSupport.run(Self.tool, ["delete", suite])
        }
        if let savedPane {
            _ = try? UITestSupport.run(Self.tool, ["write", Self.domain, "SettingsPane", "-string", savedPane])
        }
        if let folder {
            try? FileManager.default.removeItem(at: folder)
        }
    }

    static func read(_ key: String, in domain: String = domain) -> String? {
        (try? UITestSupport.run(tool, ["read", domain, key]))?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // The template with its incident, timestamp and version changed, its file dated as its timestamp.
    static func writeReport(incident: String, at date: Date, into folder: URL) throws {
        let version =
            Bundle(for: ReportsUITests.self).object(forInfoDictionaryKey: "CFBundleShortVersionString")
            as? String ?? "0.1.0"
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SS Z"
        let text = try String(contentsOf: template, encoding: .utf8)
            .replacingOccurrences(of: "5EED0000-1234-4567-89AB-CDEF01234567", with: incident)
            .replacingOccurrences(of: "2026-10-27 22:15:01.00 +0700", with: formatter.string(from: date))
            .replacingOccurrences(of: "\"0.1.0\"", with: "\"\(version)\"")
        let file = folder.appending(path: "OSMatesWorker-\(incident.prefix(8)).ips")
        try Data(text.utf8).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
    }

    @MainActor
    private func launch(accepts: String = "crash,hang,usage") {
        app = UITestSupport.application()
        app.launchEnvironment["OSMATES_TEST_DIAGNOSTIC_REPORTS"] = folder.appending(path: "diagnostics").path
        app.launchArguments += [
            "-TestReportsFolder", folder.path, "-TestReportsAccepts", accepts, "-SettingsPane", "general",
        ]
        app.launch()
        app.typeKey(",", modifierFlags: .command)
        let privacy = app.toolbars.buttons["Privacy"]
        XCTAssertTrue(privacy.waitForExistence(timeout: 10))
        privacy.click()
        XCTAssertTrue(element("settings.reports.crash").waitForExistence(timeout: 10))
    }

    @MainActor
    private func element(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any)[identifier].firstMatch
    }

    @MainActor
    private func click(_ identifier: String) {
        let control = element(identifier)
        UITestSupport.reveal(control, in: app.windows.containing(.any, identifier: identifier).firstMatch)
        control.click()
    }

    private var posted: [URL] {
        (try? FileManager.default.contentsOfDirectory(
            at: folder.appending(path: "posted"), includingPropertiesForKeys: nil)) ?? []
    }

    private var outbox: [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: folder.appending(path: "Reports/outbox").path)) ?? []
    }

    @MainActor
    private func showReports() -> String {
        click("settings.reports.show")
        XCTAssertTrue(element("reports.sheet").waitForExistence(timeout: 10))
        let row = element("reports.row")
        guard row.waitForExistence(timeout: 10) else { return "" }
        row.click()
        let json = element("reports.json").staticTexts.firstMatch
        XCTAssertTrue(json.waitForExistence(timeout: 10))
        return UITestSupport.text(of: json)
    }

    @MainActor
    func testBothSwitchesStartOffAndNothingIsWritten() {
        launch()
        XCTAssertEqual(element("settings.reports.crash").value as? Int, 0)
        XCTAssertEqual(element("settings.reports.usage").value as? Int, 0)
        sleep(3)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appending(path: "Reports").path))
        XCTAssertTrue(posted.isEmpty)
        XCTAssertNil(Self.read("SendsCrashReports", in: suite))
        XCTAssertNil(Self.read("SendsUsageStatistics", in: suite))
    }

    @MainActor
    func testTurningCrashReportsOnSendsOnlyWhatCameAfter() throws {
        launch()
        click("settings.reports.crash")
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 30) { !self.posted.isEmpty })
        let posted = try posted.map { try String(contentsOf: $0, encoding: .utf8) }
        XCTAssertEqual(posted.count, 1)
        XCTAssertTrue(posted[0].contains(Self.later), posted[0])
        XCTAssertFalse(posted[0].contains(Self.earlier))
    }

    @MainActor
    func testShowReportsShowsTheJSONWithoutPlantedNames() {
        launch(accepts: "none")
        click("settings.reports.crash")
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 30) { !self.outbox.isEmpty })
        let json = showReports()
        XCTAssertTrue(json.contains("\"kind\":\"crash\""), json)
        for name in Self.planted {
            XCTAssertFalse(json.contains(name), name)
        }
    }

    @MainActor
    func testAnEndpointThatTakesNothingKeepsTheReport() {
        launch(accepts: "none")
        click("settings.reports.crash")
        let waiting = element("settings.reports.waiting")
        XCTAssertTrue(waiting.waitForExistence(timeout: 30))
        XCTAssertTrue(UITestSupport.text(of: waiting).contains("osmates.com doesn't take reports yet"))
        XCTAssertEqual(outbox.count, 1)
        XCTAssertTrue(posted.isEmpty)
    }

    @MainActor
    func testTurningOffEmptiesWaiting() {
        launch(accepts: "none")
        click("settings.reports.crash")
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 30) { !self.outbox.isEmpty })
        click("settings.reports.crash")
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { self.outbox.isEmpty })
        click("settings.reports.show")
        XCTAssertTrue(element("reports.sheet").waitForExistence(timeout: 10))
        XCTAssertFalse(element("reports.row").exists)
    }

    @MainActor
    func testThePanePassesTheAccessibilityAudit() throws {
        launch(accepts: "none")
        click("settings.reports.crash")
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 30) { !self.outbox.isEmpty })
        try UITestSupport.audit(app)
    }

    @MainActor
    func testTheSheetPassesTheAccessibilityAudit() throws {
        launch(accepts: "none")
        click("settings.reports.crash")
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 30) { !self.outbox.isEmpty })
        _ = showReports()
        try UITestSupport.audit(app)
    }
}
