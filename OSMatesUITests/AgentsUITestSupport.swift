import Foundation
import OSMatesDomain
import XCTest

// The Agents destinations of the library's sidebar (ADR-0155).
extension UITestSupport {
    @MainActor
    static func openAgents(_ app: XCUIApplication, section: String) -> XCUIElement {
        let window = library(of: app)
        let row = window.descendants(matching: .any)["library.sidebar.\(section)"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.click()
        return window
    }

    // Activity's table, by its identifier alone: macOS may expose a Table as its scroll area.
    @MainActor
    static func activityTable(of app: XCUIApplication, timeout: TimeInterval) -> XCUIElement {
        let table = app.descendants(matching: .any)["agents.activity.table"].firstMatch
        let problem = app.descendants(matching: .any)["agents.activity.problem"].firstMatch
        let unavailable = app.staticTexts.matching(NSPredicate(format: "value IN %@", unavailableTitles)).firstMatch
        XCTAssertTrue(
            table.waitForExistence(timeout: timeout),
            problem.exists
                ? "no table; its footer says \(text(of: problem))"
                : unavailable.exists ? "no table; \(text(of: unavailable)) shows" : "no table")
        return table
    }

    // One recorded session of an agent, which starts the machine and stops it again: one machine runs at a time.
    @MainActor
    static func record(on machine: String) throws {
        try osmates("vm", "set", machine, "--record", "on")
        try osmates("vm", "start", machine)
        let session = try mcpSession(on: machine)
        try session.call("vm_exec", ["vm": machine, "argv": ["/bin/true"]])
        session.end()
        try osmates("vm", "stop", machine)
    }

    // Recordings filtered to `machine`: its picker names it, and its table lists that machine's and not `other`'s.
    @MainActor
    static func expectRecordings(of machine: String, without other: String, in app: XCUIApplication) {
        let picker = app.popUpButtons["agents.recordings.machine"]
        XCTAssertTrue(picker.waitForExistence(timeout: 10))
        XCTAssertEqual(picker.value as? String, machine)
        // macOS 27 shows a SwiftUI Table as an outline.
        let table = app.outlines["agents.recordings.table"]
        XCTAssertTrue(table.waitForExistence(timeout: 10))
        XCTAssertTrue(table.staticTexts[machine].waitForExistence(timeout: 10))
        XCTAssertFalse(table.staticTexts[other].exists)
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
