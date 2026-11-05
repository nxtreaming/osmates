import Foundation
import XCTest

// In a home of the test's own, so that the person's ~/.local/bin and ~/.zprofile are never read (ADR-0127 point 4).
final class CommandLineUITests: UITestCase {
    private var app: XCUIApplication!
    private var home: URL!

    override func setUp() async throws {
        let home = FileManager.default.temporaryDirectory.appending(
            path: "osmates-command-line-\(UUID().uuidString)", directoryHint: .isDirectory
        ).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        self.home = home
        app = await Self.application(home: home)
    }

    @MainActor
    private static func application(home: URL) -> XCUIApplication {
        let app = UITestSupport.application()
        app.launchArguments += ["-TestClientHome", home.path(percentEncoded: false)]
        return app
    }

    override func tearDown() async throws {
        await app?.terminate()
        try? FileManager.default.removeItem(at: home)
    }

    private var link: URL { home.appending(path: ".local/bin/osmates") }
    private var zprofile: URL { home.appending(path: ".zprofile") }

    private var linkTarget: String? {
        try? FileManager.default.destinationOfSymbolicLink(atPath: link.path(percentEncoded: false))
    }

    private var helper: String {
        UITestSupport.products.appending(path: "OSMates.app/Contents/Helpers/osmates").resolvingSymlinksInPath()
            .path(percentEncoded: false)
    }

    private var zprofileText: String? {
        try? String(contentsOf: zprofile, encoding: .utf8)
    }

    @MainActor
    private func element(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any)[identifier].firstMatch
    }

    @MainActor
    private func openGeneral() {
        app.launch()
        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(app.toolbars.buttons["General"].waitForExistence(timeout: 10))
        app.toolbars.buttons["General"].click()
        XCTAssertTrue(element("settings.commandLine").waitForExistence(timeout: 10))
    }

    @MainActor
    private func toggle(_ identifier: String) {
        let toggle = element(identifier)
        UITestSupport.reveal(toggle, in: app.windows.containing(.any, identifier: identifier).firstMatch)
        toggle.click()
    }

    @MainActor
    func testTurnsBothOnAndOff() throws {
        openGeneral()
        XCTAssertEqual(element("settings.commandLine").value as? Int, 0, "off in a new home")

        toggle("settings.commandLine")
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) { self.linkTarget == self.helper }, "\(linkTarget ?? "none")")
        XCTAssertTrue(
            app.staticTexts.containing(UITestSupport.texts("BEGINSWITH", "Turn on Add ~/.local/bin"))
                .firstMatch.waitForExistence(timeout: 10), "the link asks for the PATH switch")
        XCTAssertNil(zprofileText, "the link switch writes no PATH line")

        toggle("settings.commandLinePath")
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { self.zprofileText != nil })
        let lines = try XCTUnwrap(zprofileText).split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.count, 2)
        XCTAssertTrue(lines[0].hasPrefix("# OSMates made this file;"), lines[0])
        XCTAssertTrue(lines[1].hasPrefix(#"case ":$PATH:" in *":$HOME/.local/bin:"*)"#), lines[1])

        toggle("settings.commandLine")
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { self.linkTarget == nil })
        XCTAssertNotNil(zprofileText, "turning the link off leaves the lines")
        toggle("settings.commandLinePath")
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { self.zprofileText == nil }, "the file it made goes")
        XCTAssertFalse(FileManager.default.fileExists(atPath: link.path(percentEncoded: false)))
    }

    @MainActor
    func testKeepsThePathForOtherTools() throws {
        let folder = home.appending(path: ".local/bin")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: folder.appending(path: "claude"))
        openGeneral()

        toggle("settings.commandLinePath")
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { self.zprofileText != nil })
        let path = element("settings.commandLinePath")
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) {
                (path.label + " " + (path.value as? String ?? "")).contains("~/.local/bin also holds claude.")
                    || self.app.staticTexts.containing(
                        UITestSupport.texts("CONTAINS", "~/.local/bin also holds claude.")
                    )
                    .firstMatch.exists
            }, "the PATH switch names the other command")
        toggle("settings.commandLine")
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { self.linkTarget == self.helper })
        toggle("settings.commandLine")
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { self.linkTarget == nil })
        XCTAssertNotNil(zprofileText, "the lines stay for claude")
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appending(path: "claude").path))
    }

    @MainActor
    func testPassesTheAccessibilityAudit() throws {
        openGeneral()
        toggle("settings.commandLine")
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { self.linkTarget != nil })
        try UITestSupport.audit(
            app, window: app.windows.containing(.any, identifier: "settings.commandLine").firstMatch)
    }
}
