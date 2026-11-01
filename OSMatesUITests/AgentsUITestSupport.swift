import Foundation
import OSMatesDomain
import XCTest

// The Agents window, as the person opens it from the Window menu, and its sections (ADR-0107 point 1).
extension UITestSupport {
    @MainActor
    static func openAgents(_ app: XCUIApplication, section: String) -> XCUIElement {
        app.menuBars.menuBarItems["Window"].click()
        app.menuItems["Agents"].click()
        let row = app.descendants(matching: .any)["agents.section.\(section)"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.click()
        return app.windows.containing(.any, identifier: "agents.section.\(section)").firstMatch
    }

    // Activity's table, by its identifier alone: macOS may expose a Table as its scroll area.
    @MainActor
    static func activityTable(of app: XCUIApplication, timeout: TimeInterval) -> XCUIElement {
        let table = app.descendants(matching: .any)["agents.activity.table"].firstMatch
        let problem = app.descendants(matching: .any)["agents.activity.problem"].firstMatch
        let unavailable = app.staticTexts["OSMates Is Not Running"]
        XCTAssertTrue(
            table.waitForExistence(timeout: timeout),
            problem.exists
                ? "no table; its footer says \(text(of: problem))"
                : unavailable.exists ? "no table; OSMates Is Not Running shows" : "no table")
        return table
    }

    // The runner, which `osmates agents allow` names by its path.
    static var runner: String {
        Bundle.main.executablePath ?? CommandLine.arguments[0]
    }

    // osmatesd's CPU time so far, as ps gives it.
    static func daemonCPUTime() throws -> TimeInterval {
        let pid =
            try run(URL(filePath: "/usr/bin/pgrep"), ["-x", "osmatesd"])
            .split(separator: "\n").first.map(String.init) ?? ""
        let time = try run(URL(filePath: "/bin/ps"), ["-o", "time=", "-p", pid])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // [[hh:]mm:]ss.cc
        return time.split(separator: ":").reduce(0) { $0 * 60 + (Double($1) ?? 0) }
    }
}
