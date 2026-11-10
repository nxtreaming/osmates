import Foundation
import OSMatesDomain
import XCTest

// osmatesd runs with TestCredentialsInMemory, so nothing reaches the login keychain (ADR-0160).
final class AgentCredentialsUITests: UITestCase {
    static let inMemory = "TestCredentialsInMemory"
    private var app: XCUIApplication!
    private var made: [String] = []
    private var folder: URL?

    // A value no screen could show by chance, which every check below looks for.
    private let value = "osm-ui-" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()

    override func setUp() async throws {
        // Run last: osmatesd starts again on the person's keychain once the default is gone.
        addTeardownBlock { Self.restartDaemon() }
        let saved = UITestSupport.SavedDefault(domain: UITestSupport.daemonDomain, key: Self.inMemory)
        addTeardownBlock { saved.restore() }
        let before = Self.daemonProcess()
        try UITestSupport.run(
            UITestSupport.defaults, ["write", UITestSupport.daemonDomain, Self.inMemory, "-bool", "YES"])
        Self.restartDaemon()
        // Nothing is added unless the osmatesd that answers is one that started with the default.
        let after = Self.daemonProcess()
        guard after != nil, after != before else {
            throw XCTSkip("osmatesd did not start again with \(Self.inMemory), so no credential is added")
        }
        app = await UITestSupport.launch()
    }

    override func tearDown() async throws {
        for name in made.reversed() {
            UITestSupport.remove(name)
        }
        await app?.terminate()
        if let folder {
            try? FileManager.default.removeItem(at: folder)
        }
    }

    static func restartDaemon() {
        _ = try? UITestSupport.run(
            URL(filePath: "/bin/launchctl"), ["kickstart", "-k", "gui/\(getuid())/\(UITestSupport.daemonDomain)"])
        _ = UITestSupport.waitUntil(timeout: 30) { (try? UITestSupport.osmates("vm", "list", "--json")) != nil }
    }

    static func daemonProcess() -> String? {
        let printed = try? UITestSupport.run(
            URL(filePath: "/bin/launchctl"), ["print", "gui/\(getuid())/\(UITestSupport.daemonDomain)"])
        return printed?.split(separator: "\n").first { $0.trimmingCharacters(in: .whitespaces).hasPrefix("pid = ") }
            .map { $0.trimmingCharacters(in: .whitespaces) }
    }

    // A machine on an allowlist that lets api.example.com through; the test deletes it.
    @MainActor
    private func machine() throws -> String {
        let name = UITestSupport.uniqueName()
        made.append(name)
        try UITestSupport.osmates(
            "vm", "create", name, "--memory", "1G", "--disk", "8G", "--egress", "allowlist", "--allow",
            "api.example.com")
        return name
    }

    @MainActor
    private func credentials() throws -> [CredentialSummary] {
        try PublishedJSON.decoder().decode(
            [CredentialSummary].self, from: Data(UITestSupport.osmates("credential", "list", "--json").utf8))
    }

    @MainActor
    private func shownSheet(_ identifier: String) -> XCUIElement {
        let sheet = app.descendants(matching: .any)[identifier].firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 10), identifier)
        return sheet
    }

    // What the app exposes to assistive apps, which XCTest reads as VoiceOver would.
    @MainActor
    private func assertTheValueShowsNowhere(_ file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(
            app.debugDescription.contains(value), "the value is in the accessibility tree", file: file, line: line)
    }

    @MainActor
    func testAddsGrantsAndRevokesWithoutShowingTheValue() throws {
        let name = try machine()
        let credential = "ui-" + UUID().uuidString.prefix(6).lowercased()
        let window = UITestSupport.openAgents(app, section: "credentials")
        window.buttons["agents.credentials.add"].click()

        var sheet = shownSheet("credential.sheet")
        sheet.textFields["credential.name"].click()
        sheet.textFields["credential.name"].typeText(credential)
        sheet.textFields["credential.host"].click()
        sheet.textFields["credential.host"].typeText("api.example.com")
        sheet.textFields["credential.variable"].click()
        sheet.textFields["credential.variable"].typeText("EXAMPLE_TOKEN")
        let field = sheet.secureTextFields["credential.value"]
        XCTAssertTrue(field.exists, "the value goes in a secure field")
        field.click()
        field.typeText(value)
        assertTheValueShowsNowhere()
        try UITestSupport.audit(app)
        sheet.buttons["credential.save"].click()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { !sheet.exists })

        let row = window.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == %@ AND label == %@", "agents.credentials.row", credential)
        ).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        let listed = try credentials()
        XCTAssertEqual(listed.map(\.name), [credential], "`osmates credential list` sees it")
        XCTAssertEqual(listed.first?.variable, "EXAMPLE_TOKEN")
        XCTAssertFalse(try UITestSupport.osmates("credential", "list", "--json").contains(value))
        assertTheValueShowsNowhere()

        row.click()
        window.buttons["agents.credentials.grant"].click()
        sheet = shownSheet("credentialGrant.sheet")
        UITestSupport.choose(containing: name, in: sheet.popUpButtons["credentialGrant.machine"])
        try UITestSupport.audit(app)
        // Return must not grant by accident.
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(sheet.exists)
        XCTAssertEqual(try credentials().first?.grants.count, 0)
        sheet.buttons["credentialGrant.save"].click()
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) { (try? self.credentials())?.first?.grants.map(\.machine) == [name] })
        let grant = window.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == %@ AND label == %@", "agents.credentials.grantRow", name)
        ).firstMatch
        XCTAssertTrue(grant.waitForExistence(timeout: 10))
        let info = try UITestSupport.osmates("vm", "info", name, "--json")
        XCTAssertTrue(info.contains(credential) && !info.contains(value), "the machine holds the grant, not the value")
        try UITestSupport.audit(app)
        assertTheValueShowsNowhere()

        // The machine's Settings lists what is granted to it.
        let settings = MachineSettingsUITestSupport.open(name, in: app)
        settings.pane("Agents").click()
        let granted = MachineSettingsUITestSupport.element("settings.credentials.row", in: settings)
        XCTAssertTrue(granted.waitForExistence(timeout: 10))
        try UITestSupport.audit(app, window: settings)
        assertTheValueShowsNowhere()
        settings.typeKey("w", modifierFlags: .command)

        let library = UITestSupport.library(of: app)
        grant.click()
        library.buttons["agents.credentials.revoke"].click()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { (try? self.credentials())?.first?.grants.isEmpty == true })

        row.click()
        library.menuButtons["agents.credentials.menu"].click()
        library.menuItems["agents.credentials.remove"].click()
        let remove = app.buttons["Remove"].firstMatch
        XCTAssertTrue(remove.waitForExistence(timeout: 5))
        remove.click()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { (try? self.credentials())?.isEmpty == true })
        assertTheValueShowsNowhere()
    }

    // The app reads TestAppEdition's Free; osmatesd, a Debug beta, still takes what the command line sets up.
    @MainActor
    func testFreeLeavesRevokingOn() throws {
        let name = try machine()
        let credential = "ui-" + UUID().uuidString.prefix(6).lowercased()
        try UITestSupport.osmates(
            "credential", "add", credential, "--header", "Authorization", "--prefix", "Bearer ", "--host",
            "api.example.com", input: value)
        try UITestSupport.osmates("credential", "grant", credential, name)
        app.terminate()
        let folder = FileManager.default.temporaryDirectory.appending(path: "osmates-edition-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        self.folder = folder
        let file = folder.appending(path: "edition.json")
        try JSONEncoder().encode(Entitlement.free(.builtFromSource)).write(to: file)
        app = UITestSupport.application()
        app.launchArguments += ["-TestAppEdition", file.path(percentEncoded: false)]
        app.launch()

        let window = UITestSupport.openAgents(app, section: "credentials")
        let grant = window.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == %@ AND label == %@", "agents.credentials.grantRow", name)
        ).firstMatch
        XCTAssertTrue(grant.waitForExistence(timeout: 15))
        XCTAssertFalse(window.buttons["agents.credentials.add"].isEnabled)
        XCTAssertTrue(window.descendants(matching: .any)["agents.credentials.requirement"].firstMatch.exists)
        grant.click()
        XCTAssertFalse(window.buttons["agents.credentials.grant"].isEnabled)
        XCTAssertTrue(window.buttons["agents.credentials.revoke"].isEnabled)
        try UITestSupport.audit(app)
        window.buttons["agents.credentials.revoke"].click()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { (try? self.credentials())?.first?.grants.isEmpty == true })
        _ = try? UITestSupport.osmates("credential", "remove", credential)
        assertTheValueShowsNowhere()
    }
}
