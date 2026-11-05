import Foundation
import OSMatesDomain
import OSMatesTesting
import XCTest

// Help > Collect Diagnostics… and `osmates diagnostics` make the same archive (ADR-0100 points 1 and 14). In Debug
// builds both read their report folders from OSMATES_TEST_DIAGNOSTIC_REPORTS, here the anonymized reports of macOS
// 27.0.1, the panic of 2026-10-26 among them.
final class DiagnosticsUITests: UITestCase {
    static let variable = "OSMATES_TEST_DIAGNOSTIC_REPORTS"
    static let fixtures = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Packages/OSMatesKit/Tests/OSMatesDomainTests/Fixtures/Diagnostics")

    private var app: XCUIApplication!
    private var folder: URL!

    private var reports: URL { folder.appending(path: "reports") }

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "diagnostics-ui-\(UUID().uuidString)")
        try Self.copyFixtures(to: folder.appending(path: "reports"))
        let reports = reports.path
        app = await MainActor.run {
            let app = UITestSupport.application()
            app.launchEnvironment[Self.variable] = reports
            app.launch()
            return app
        }
    }

    override func tearDown() async throws {
        await app?.terminate()
        try? FileManager.default.removeItem(at: folder)
    }

    // user/ and system/, changed now so that they are in the window.
    static func copyFixtures(to target: URL) throws {
        for part in ["user", "system"] {
            let destination = target.appending(path: part)
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            for name in try FileManager.default.contentsOfDirectory(atPath: fixtures.appending(path: part).path) {
                let copy = destination.appending(path: name)
                try FileManager.default.copyItem(at: fixtures.appending(path: "\(part)/\(name)"), to: copy)
                try FileManager.default.setAttributes([.modificationDate: Date.now], ofItemAtPath: copy.path)
            }
        }
    }

    @MainActor
    private func element(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any)[identifier].firstMatch
    }

    @MainActor
    private func openSheet() {
        let help = app.menuBars.menuBarItems["Help"]
        help.click()
        help.menus.menuItems["Collect Diagnostics…"].click()
        XCTAssertTrue(element("diagnostics.sheet").waitForExistence(timeout: 20))
        XCTAssertTrue(element("diagnostics.part.logs").waitForExistence(timeout: 20))
    }

    @MainActor
    func testHelpMenuOffersCollectDiagnostics() {
        let help = app.menuBars.menuBarItems["Help"]
        help.click()
        XCTAssertTrue(help.menus.menuItems["Collect Diagnostics…"].isEnabled)
        app.typeKey(.escape, modifierFlags: [])
    }

    @MainActor
    func testSheetListsWhatGoesIn() {
        openSheet()
        for part in ["logs", "reports", "panics", "machines", "guest", "audit"] {
            XCTAssertTrue(element("diagnostics.part.\(part)").exists, part)
        }
        XCTAssertEqual(element("diagnostics.part.audit").value as? Int, 0, "agent activity is off")
        XCTAssertEqual(element("diagnostics.part.logs").value as? Int, 1)
        XCTAssertEqual(element("diagnostics.hidePersonalDetails").value as? Int, 1)
        XCTAssertTrue(element("diagnostics.never").exists)
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(element("diagnostics.sheet").waitForNonExistence(timeout: 5), "Esc cancels")
        openSheet()
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(app.buttons["Save"].waitForExistence(timeout: 10), "Return is Save…")
        app.typeKey(.escape, modifierFlags: [])
    }

    // The command line names no machine, so the sheet's goes to None.
    @MainActor
    private func chooseNoMachine() {
        element("diagnostics.machine").click()
        app.menuItems["None"].click()
    }

    @MainActor
    private func save(into folder: URL, replacing: Bool = false) {
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(app.buttons["Save"].waitForExistence(timeout: 10))
        app.typeKey("g", modifierFlags: [.command, .shift])
        app.typeText(folder.path + "\n")
        app.typeKey("a", modifierFlags: .command)
        app.typeText("diagnostics.zip\n")
        if replacing {
            // The save panel's own sheet: an unscoped query also finds the Touch Bar's copy.
            let replace = app.sheets.buttons["Replace"].firstMatch
            XCTAssertTrue(replace.waitForExistence(timeout: 5))
            replace.click()
        }
        XCTAssertTrue(element("diagnostics.saved").waitForExistence(timeout: 240))
    }

    @MainActor
    func testSavesTheArchive() throws {
        let target = folder.appending(path: "saved")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        openSheet()
        save(into: target)
        let file = target.appending(path: "diagnostics.zip")
        let first = try Data(contentsOf: file)
        XCTAssertFalse(try ZipReader(first).entries.isEmpty)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)
        XCTAssertTrue(element("diagnostics.showInFinder").exists)
        element("diagnostics.done").click()
        XCTAssertTrue(element("diagnostics.sheet").waitForNonExistence(timeout: 5))

        openSheet()
        save(into: target, replacing: true)
        let second = try Data(contentsOf: file)
        XCTAssertNotEqual(first, second, "the new archive, of a later time")
        XCTAssertNotNil(try ZipReader(second).text("manifest.json"))
        element("diagnostics.done").click()
    }

    @MainActor
    func testAppAndCommandLineMakeTheSameBundle() throws {
        let target = folder.appending(path: "app")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        openSheet()
        chooseNoMachine()
        save(into: target)
        element("diagnostics.done").click()
        let fromApp = try ZipReader(try Data(contentsOf: target.appending(path: "diagnostics.zip")))

        let commandLine = folder.appending(path: "cli")
        try FileManager.default.createDirectory(at: commandLine, withIntermediateDirectories: true)
        let process = Process()
        process.executableURL = UITestSupport.cli
        process.arguments = ["diagnostics", "--output", commandLine.path]
        process.environment = ProcessInfo.processInfo.environment.merging([Self.variable: reports.path]) { $1 }
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let file = try XCTUnwrap(try FileManager.default.contentsOfDirectory(atPath: commandLine.path).first)
        let fromCommandLine = try ZipReader(try Data(contentsOf: commandLine.appending(path: file)))

        func manifest(_ zip: ZipReader) throws -> [String: Any] {
            let text = try XCTUnwrap(zip.text("manifest.json"))
            return try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        }
        func entries(_ zip: ZipReader) throws -> [String] {
            try XCTUnwrap(try manifest(zip)["entries"] as? [[String: Any]]).compactMap { entry in
                guard let path = entry["path"] as? String else { return nil }
                return path + " " + ((entry["part"] as? String) ?? "-")
            }
        }
        XCTAssertEqual(try entries(fromApp), try entries(fromCommandLine))
        let appRequest = try XCTUnwrap(try manifest(fromApp)["request"] as? [String: Any])
        let commandLineRequest = try XCTUnwrap(try manifest(fromCommandLine)["request"] as? [String: Any])
        XCTAssertEqual(appRequest["parts"] as? [String], commandLineRequest["parts"] as? [String])
        let versions = try XCTUnwrap(fromApp.text("versions.json"))
        XCTAssertEqual(versions, try XCTUnwrap(fromCommandLine.text("versions.json")))
        let system = ProcessInfo.processInfo.operatingSystemVersion
        XCTAssertTrue(versions.contains(#""macOS" : "\#(system.majorVersion).\#(system.minorVersion)"#), versions)
        // Reports are named in this Mac's zone; the fixtures' stamps are UTC+7.
        let panic = DiagnosticsRequest.stamp(Date(timeIntervalSince1970: 1_793_031_209), in: .current)
        let crash = DiagnosticsRequest.stamp(Date(timeIntervalSince1970: 1_793_114_101), in: .current)
        for zip in [fromApp, fromCommandLine] {
            XCTAssertFalse(try XCTUnwrap(zip.text("logs/osmates.log")).isEmpty)
            XCTAssertTrue(zip.text("reports/panic-\(panic).json")?.contains("panicString") == true)
            XCTAssertTrue(zip.entries.contains { $0.name.contains("/reports/memory-") })
            XCTAssertNotNil(zip.text("reports/crash-OSMatesWorker-\(crash).ips"))
            XCTAssertTrue(zip.entries.allSatisfy { !$0.name.hasSuffix(".png") })
            for entry in zip.entries {
                XCTAssertFalse(
                    entry.text.unicodeScalars.contains { $0.value < 0x20 && $0 != "\n" && $0 != "\t" && $0 != "\r" })
                XCTAssertNil(ImageMarkers.finding(inBytes: entry.text.utf8), entry.name)
                for line in entry.text.split(separator: "\n") {
                    XCTAssertNil(ImageMarkers.finding(inLine: line), "\(entry.name): \(line.prefix(80))")
                }
            }
        }
    }

    @MainActor
    func testSheetPassesTheAccessibilityAudit() throws {
        openSheet()
        try UITestSupport.audit(app)
        UITestSupport.reveal(element("diagnostics.never"), in: app.sheets.firstMatch)
        try UITestSupport.audit(app)
        app.typeKey(.escape, modifierFlags: [])
    }
}
