import AppKit
import Foundation
import XCTest

// Settings > Command Line in a home of the test's own, so that the person's ~/.local/bin and ~/.zprofile are never read
// (ADR-0127 point 4). ssh by Name is here too, read only: switching it writes the person's ~/.ssh/config (ADR-0056).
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
        SettingsUITestSupport.element(identifier, in: app)
    }

    @MainActor
    private func openCommandLine() {
        app.launch()
        SettingsUITestSupport.open("Command Line", in: app)
        XCTAssertTrue(element("settings.commandLine").waitForExistence(timeout: 10))
    }

    @MainActor
    private func toggle(_ identifier: String) {
        SettingsUITestSupport.click(identifier, in: app)
    }

    @MainActor
    func testTurnsBothOnAndOff() throws {
        openCommandLine()
        XCTAssertEqual(element("settings.commandLine").value as? Int, 0, "off in a new home")

        toggle("settings.commandLine")
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) { self.linkTarget == self.helper }, "\(linkTarget ?? "none")")
        XCTAssertTrue(
            element("settings.commandLine.asksForThePath").waitForExistence(timeout: 10),
            "the link asks for the PATH switch")
        XCTAssertTrue(
            UITestSupport.text(of: element("settings.commandLine.asksForThePath")).hasPrefix(
                "Turn on Add ~/.local/bin"))
        XCTAssertNil(zprofileText, "the link switch writes no PATH line")

        toggle("settings.commandLinePath")
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { self.zprofileText != nil })
        let lines = try XCTUnwrap(zprofileText).split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.count, 2)
        XCTAssertTrue(lines[0].hasPrefix("# OSMates made this file;"), lines[0])
        XCTAssertTrue(lines[1].hasPrefix(#"case ":$PATH:" in *":$HOME/.local/bin:"*)"#), lines[1])
        XCTAssertFalse(element("settings.commandLine.asksForThePath").exists)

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
        openCommandLine()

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

    // A startup file OSMates can't write shows its lines with Copy, which puts them on the pasteboard.
    @MainActor
    func testAFileThatCantBeChangedShowsItsLines() throws {
        try Data("export EDITOR=vi\n".utf8).write(to: zprofile)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o444], ofItemAtPath: zprofile.path(percentEncoded: false))
        openCommandLine()

        toggle("settings.commandLinePath")

        let lines = element("settings.commandLine.lines")
        XCTAssertTrue(lines.waitForExistence(timeout: 10))
        XCTAssertTrue(element("settings.commandLine.readOnly").exists)
        let shown = UITestSupport.text(of: lines)
        XCTAssertTrue(shown.contains("$HOME/.local/bin"), shown)
        toggle("settings.commandLine.lines.copy")
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 5) { NSPasteboard.general.string(forType: .string) == shown + "\n" })
        XCTAssertEqual(zprofileText, "export EDITOR=vi\n", "the file stays as it was")
    }

    // The switch the Overview's Turn On… opens, which General no longer has.
    @MainActor
    func testSSHByNameIsHere() throws {
        openCommandLine()
        let ssh = element("settings.ssh")
        XCTAssertTrue(ssh.waitForExistence(timeout: 10))
        XCTAssertNotNil(ssh.value as? Int)
        let words =
            ssh.label + " "
            + app.staticTexts.allElementsBoundByIndex.map(UITestSupport.text(of:))
            .joined(separator: " ")
        XCTAssertTrue(words.contains("~/.ssh/config"), "it says what it writes")

        SettingsUITestSupport.open("General", in: app)
        XCTAssertTrue(element("settings.menuBarExtra").waitForExistence(timeout: 10))
        XCTAssertFalse(element("settings.ssh").exists)
        XCTAssertFalse(element("settings.commandLine").exists)
    }

    @MainActor
    func testPassesTheAccessibilityAudit() throws {
        openCommandLine()
        toggle("settings.commandLine")
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { self.linkTarget != nil })
        try UITestSupport.audit(app, window: SettingsUITestSupport.window(of: app))
    }
}
