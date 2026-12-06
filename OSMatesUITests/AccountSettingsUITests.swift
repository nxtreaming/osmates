import OSMatesDomain
import XCTest

// Settings > Account over the Debug app's TestAppEdition, and the Power pane's toggles a Free Mac leaves out
// (ADR-0164 point 18). osmatesd's own edition is that of a build before 1.0.0 without the private package, everything,
// so a setting a test turns on still goes through.
final class AccountSettingsUITests: UITestCase {
    private var app: XCUIApplication!
    private var folder: URL?
    private var made: [String] = []
    static let day = Date(timeIntervalSince1970: 1_800_000_000)

    override func tearDown() async throws {
        for name in made {
            UITestSupport.remove(name)
        }
        await app?.terminate()
        if let folder {
            try? FileManager.default.removeItem(at: folder)
        }
    }

    // Through the argument domain, which writes nothing to the person's defaults.
    @MainActor
    private func launch(_ entitlement: Entitlement?) throws {
        app = UITestSupport.application()
        if let entitlement {
            let folder = FileManager.default.temporaryDirectory.appending(path: "osmates-edition-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            self.folder = folder
            let file = folder.appending(path: "edition.json")
            try JSONEncoder().encode(entitlement).write(to: file)
            app.launchArguments += ["-TestAppEdition", file.path(percentEncoded: false)]
        }
        app.launch()
    }

    @MainActor
    private func element(_ identifier: String) -> XCUIElement {
        SettingsUITestSupport.element(identifier, in: app)
    }

    @MainActor
    private func text(_ identifier: String) -> String {
        let element = element(identifier)
        XCTAssertTrue(element.waitForExistence(timeout: 10), identifier)
        return UITestSupport.text(of: element)
    }

    // A Debug build before 1.0.0 without the private package runs everything, says why, and links no agreement.
    @MainActor
    func testABuildBeforeOnePointZeroRunsEverythingAndSaysWhy() throws {
        try launch(nil)
        SettingsUITestSupport.open("Account", in: app)

        XCTAssertEqual(text("settings.account.edition"), "OSMates Pro")
        let standing = text("settings.account.standing")
        XCTAssertTrue(standing.contains("Before OSMates 1.0, a copy without account sign-in runs everything"))
        XCTAssertFalse(element("settings.account.updatesThrough").exists, "a build before 1.0.0 has no year of updates")
        XCTAssertTrue(text("settings.account.feature.watchdog").contains("Included"))
        XCTAssertTrue(element("settings.account.plans").exists)
        XCTAssertFalse(element("settings.account.licenseAgreement").exists, "the agreement covers the private package")
    }

    // What Free includes, what Pro adds, and the plans; no badge, countdown or price.
    @MainActor
    func testFreeSaysWhatProAddsAndLinksThePlans() throws {
        try launch(.free(.account))
        SettingsUITestSupport.open("Account", in: app)

        XCTAssertEqual(text("settings.account.edition"), "OSMates Free")
        XCTAssertTrue(text("settings.account.free").contains("for any use"))
        for feature in EditionFeature.allCases {
            XCTAssertTrue(text("settings.account.feature.\(feature.rawValue)").contains("Not included"), "\(feature)")
        }
        XCTAssertTrue(element("settings.account.plans").exists)
        XCTAssertTrue(element("settings.account.licenseAgreement").exists)
        XCTAssertFalse(app.staticTexts.containing(UITestSupport.texts("CONTAINS", "$")).firstMatch.exists)
    }

    @MainActor
    func testProShowsItsYearOfUpdates() throws {
        try launch(
            Entitlement(
                edition: .pro, basis: .account, features: Set(EditionFeature.allCases),
                updateWindows: [UpdateWindow(from: Self.day.addingTimeInterval(-365 * 86_400), until: Self.day)],
                validThrough: Self.day.addingTimeInterval(-300 * 86_400)))
        SettingsUITestSupport.open("Account", in: app)

        XCTAssertEqual(text("settings.account.edition"), "OSMates Pro")
        XCTAssertEqual(text("settings.account.updatesThrough"), Self.day.formatted(.dateTime.day().month().year()))
        XCTAssertTrue(element("settings.account.validThrough").exists)
    }

    // Pro bought before 1.0 has no year yet: the row says it starts with 1.0, with no badge or countdown (ADR-0222).
    @MainActor
    func testProBoughtBeforeOnePointZeroSaysWhenItsYearStarts() throws {
        try launch(
            Entitlement(
                edition: .pro, basis: .account, features: Set(EditionFeature.allCases), updatesFrom: "1.0.0",
                validThrough: Self.day))
        SettingsUITestSupport.open("Account", in: app)

        XCTAssertEqual(text("settings.account.edition"), "OSMates Pro")
        XCTAssertEqual(text("settings.account.updatesFrom"), "A year from OSMates 1.0")
        XCTAssertEqual(
            text("settings.account.updatesFromDetail"),
            "Your year of updates starts on the day OSMates 1.0 comes out. Until then, every beta runs as Pro.")
        XCTAssertFalse(element("settings.account.updatesThrough").exists)
        XCTAssertTrue(element("settings.account.validThrough").exists)
    }

    @MainActor
    func testALapsedMacSaysWhyItRunsFree() throws {
        try launch(.free(.account, lapse: .ended(on: Self.day)))
        SettingsUITestSupport.open("Account", in: app)

        XCTAssertEqual(text("settings.account.edition"), "OSMates Free")
        XCTAssertTrue(text("settings.account.standing").contains("license ended"))
    }

    // Free: keep-awake and Start at Login are enabled; the watchdog is off and dimmed, with the footer and its actions.
    // Account Settings… turns Settings to Account.
    @MainActor
    func testFreeDisablesTheWatchdogWithTheFooter() throws {
        try launch(.free(.account))
        let name = UITestSupport.uniqueName()
        made.append(name)
        try UITestSupport.createMachine(name)
        let window = MachineSettingsUITestSupport.open(name, in: app)
        window.pane("Power").click()

        for identifier in ["settings.keepAwake", "settings.startAtLogin"] {
            let toggle = MachineSettingsUITestSupport.element(identifier, in: window)
            XCTAssertTrue(toggle.waitForExistence(timeout: 10), identifier)
            XCTAssertTrue(toggle.isEnabled, identifier)
            XCTAssertFalse(MachineSettingsUITestSupport.element("\(identifier).requirement", in: window).exists)
        }
        let watchdog = MachineSettingsUITestSupport.element("settings.watchdog", in: window)
        XCTAssertTrue(watchdog.waitForExistence(timeout: 10))
        XCTAssertFalse(watchdog.isEnabled)
        let requirement = MachineSettingsUITestSupport.element("settings.watchdog.requirement", in: window)
        XCTAssertEqual(UITestSupport.text(of: requirement), "Requires OSMates Pro.")
        XCTAssertTrue(MachineSettingsUITestSupport.element("settings.watchdog.openPage", in: window).exists)

        MachineSettingsUITestSupport.click(
            MachineSettingsUITestSupport.element("settings.watchdog.accountSettings", in: window), in: window)
        XCTAssertTrue(element("settings.account.edition").waitForExistence(timeout: 10))
    }

    // A setting on before the Mac ran Free stays enabled, so it can be turned off; then it needs Pro to come back.
    @MainActor
    func testAToggleThatIsOnCanBeTurnedOff() throws {
        try launch(.free(.account))
        let name = UITestSupport.uniqueName()
        made.append(name)
        try UITestSupport.createMachine(name)
        try UITestSupport.osmates("vm", "set", name, "--watchdog")
        let window = MachineSettingsUITestSupport.open(name, in: app)
        window.pane("Power").click()
        let toggle = MachineSettingsUITestSupport.element("settings.watchdog", in: window)
        XCTAssertTrue(toggle.waitForExistence(timeout: 10))
        XCTAssertTrue(toggle.isEnabled)
        XCTAssertFalse(MachineSettingsUITestSupport.element("settings.watchdog.requirement", in: window).exists)

        MachineSettingsUITestSupport.click(toggle, in: window)
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) {
                (try? MachineSettingsUITestSupport.configuration(of: name))??.watchdog == false
            })
        XCTAssertTrue(
            MachineSettingsUITestSupport.element("settings.watchdog.requirement", in: window).waitForExistence(
                timeout: 10))
        XCTAssertFalse(toggle.isEnabled)
    }

    @MainActor
    func testAccountPassesTheAccessibilityAudit() throws {
        try launch(.free(.account))
        let window = SettingsUITestSupport.open("Account", in: app)
        XCTAssertTrue(element("settings.account.edition").waitForExistence(timeout: 10))
        try UITestSupport.audit(app, window: window)
    }
}
