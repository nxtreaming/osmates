import Foundation
import XCTest

// Activity: an agent's calls shown live with their outcomes and filters, a deleted machine still chosen, the trail
// verified, and an idle open section that costs osmatesd nothing (ADR-0107 points 7 and 9).
final class AgentActivityUITests: UITestCase {
    private var app: XCUIApplication!
    private var made: [String] = []

    override func setUp() async throws {
        app = await UITestSupport.launch()
    }

    override func tearDown() async throws {
        for name in made.reversed() {
            UITestSupport.remove(name)
        }
        await app?.terminate()
    }

    @MainActor
    private func machine(display: Bool = false) throws -> String {
        let name = UITestSupport.uniqueName()
        made.append(name)
        try UITestSupport.createMachine(name, display: display)
        return name
    }

    @MainActor
    private func table() -> XCUIElement {
        UITestSupport.activityTable(of: app, timeout: 20)
    }

    @MainActor
    func testShowsAnAgentsCallsLive() throws {
        let name = try machine(display: true)
        let other = try machine()
        try UITestSupport.osmates("vm", "start", name)
        let window = UITestSupport.openAgents(app, section: "activity")
        let table = table()
        let session = try UITestSupport.mcpSession(on: name)
        defer { session.end() }
        try session.call("screen_capture", ["vm": name])
        let start = Date.now
        try session.call("input_actions", ["vm": name, "actions": [["action": "mouse_move", "x": 10, "y": 10]]])
        let row = table.cells.containing(UITestSupport.texts("==", "input_actions")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 3), "the tail shows the call within 3 seconds")
        XCTAssertLessThan(Date.now.timeIntervalSince(start), 3.5)

        // Settings, narrower than the Agents window, takes the key window and leaves the table showing.
        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(app.toolbars.buttons["General"].waitForExistence(timeout: 10))
        try session.call("input_actions", ["vm": name, "actions": [["action": "mouse_move", "x": 20, "y": 20]]])
        let calls = table.cells.containing(UITestSupport.texts("==", "input_actions"))
        XCTAssertTrue(
            calls.element(boundBy: 1).waitForExistence(timeout: 3), "the tail runs on with another window in front")
        app.typeKey("w", modifierFlags: .command)

        _ = try session.start("vm_info", ["vm": other])
        let problems = window.checkBoxes["agents.activity.problems"]
        problems.click()
        XCTAssertEqual(problems.value as? Int, 1)
        XCTAssertTrue(
            table.cells.containing(UITestSupport.texts("==", "Asked")).firstMatch.waitForExistence(timeout: 10))
        problems.click()
        XCTAssertEqual(problems.value as? Int, 0)

        let otherRow = table.cells.containing(UITestSupport.texts("==", other)).firstMatch
        XCTAssertTrue(otherRow.waitForExistence(timeout: 10))
        // The menu button's own item: the status item's menu lists the machine too.
        let machines = window.menuButtons["agents.activity.machine"]
        machines.click()
        machines.menuItems[name].click()
        XCTAssertTrue(otherRow.waitForNonExistence(timeout: 5), "the other machine's call goes")
        XCTAssertTrue(row.exists, "the machine's own call stays")

        // The runner's CLI names an agent client; a person's own shell would read "You, on the command line".
        let command = table.cells.containing(UITestSupport.texts("ENDSWITH", ", on the command line")).firstMatch
        XCTAssertTrue(command.waitForExistence(timeout: 10), "vm start, from the command line")
        let from = window.menuButtons["agents.activity.from"]
        from.click()
        from.menuItems["Agents"].click()
        XCTAssertTrue(command.waitForExistence(timeout: 5), "the runner's command stays with the agents")
        XCTAssertTrue(row.exists, "the agent's call stays")
        from.click()
        from.menuItems["You"].click()
        XCTAssertTrue(command.waitForNonExistence(timeout: 5), "the runner's command is not yours")
        XCTAssertTrue(row.waitForNonExistence(timeout: 5), "the agent's call is not yours")
        from.click()
        from.menuItems["Agents"].click()
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        let search = window.searchFields.firstMatch
        search.click()
        search.typeText("input_actions")
        row.click()
        XCTAssertTrue(
            app.descendants(matching: .any)["agents.activity.inspector"].staticTexts["JSON-RPC ID"].waitForExistence(
                timeout: 5))
        try UITestSupport.audit(app)
    }

    // The CLI confirms the trail has the deleted machine whatever the sheet's accessibility shows.
    @MainActor
    func testKeepsADeletedMachine() throws {
        let name = try machine()
        try UITestSupport.osmates("vm", "info", name)
        UITestSupport.remove(name)
        made.removeAll { $0 == name }
        XCTAssertTrue(try UITestSupport.osmates("audit", "machines", "--json").contains("\"\(name)\""))
        let window = UITestSupport.openAgents(app, section: "activity")
        _ = table()
        let machines = window.menuButtons["agents.activity.machine"]
        machines.click()
        XCTAssertTrue(machines.menuItems["\(name) (deleted)"].waitForExistence(timeout: 10))
        machines.menuItems["Other Machine…"].click()
        let sheet = app.sheets.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 10))
        let deleted = sheet.cells.containing(UITestSupport.texts("==", name)).firstMatch
        XCTAssertTrue(deleted.waitForExistence(timeout: 20))
        try UITestSupport.audit(app)
        sheet.buttons["Cancel"].click()
    }

    @MainActor
    func testVerifiesTheTrail() throws {
        let window = UITestSupport.openAgents(app, section: "activity")
        window.buttons["agents.activity.verify"].click()
        XCTAssertTrue(app.descendants(matching: .any)["agents.verify.noProblem"].waitForExistence(timeout: 120))
        try UITestSupport.audit(app)
        app.sheets.firstMatch.buttons["Done"].click()
    }

    // TestActivityJournal's lines, by the app's clock in seconds since 1970.
    private struct Journal {
        struct Probe {
            var asked: Double
            var answered: Double
        }

        struct Action {
            var time: Double
            // The click or key the app was handling, 0 when none.
            var event: Double
            // The listing the change asked for.
            var generation: Int
        }

        struct Shown {
            var time: Double
            var generation: Int
            var rows: Int
            var isLoading: Bool
            // 0 for none, 1 checking, 2 done, 3 failed.
            var verification: Int
        }

        // What the table held once it had laid out and drawn a listing, its visible cells reading the listing's rows.
        struct Table {
            var time: Double
            var generation: Int
            var rows: Int
            // n of the first row's call "tail-<n>".
            var tail: Int?
        }

        var probes: [Probe] = []
        var wrote: [(time: Double, call: Int)] = []
        var pages: [Double] = []
        var actions: [Action] = []
        var shown: [Shown] = []
        var tables: [Table] = []

        init(_ file: URL) {
            let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
            for line in text.split(separator: "\n") {
                let fields = line.split(separator: " ").map(String.init)
                let number = { (index: Int) in fields.indices.contains(index) ? Double(fields[index]) : nil }
                let tail = { (index: Int) in
                    fields.indices.contains(index) && fields[index].hasPrefix("tail-")
                        ? Int(fields[index].dropFirst(5)) : nil
                }
                switch (fields.first, fields.count) {
                case ("probe", 3):
                    if let asked = number(1), let answered = number(2) {
                        probes.append(Probe(asked: asked, answered: answered))
                    }
                case ("wrote", 3):
                    if let time = number(1), let call = number(2) {
                        wrote.append((time, Int(call)))
                    }
                case ("page", 2):
                    pages += number(1).map { [$0] } ?? []
                case ("action", 4):
                    if let time = number(1), let event = number(2), let generation = number(3) {
                        actions.append(Action(time: time, event: event, generation: Int(generation)))
                    }
                case ("shown", 7):
                    if let time = number(1), let generation = number(2), let rows = number(3) {
                        shown.append(
                            Shown(
                                time: time, generation: Int(generation), rows: Int(rows), isLoading: fields[5] == "1",
                                verification: Int(fields[6]) ?? 0))
                    }
                case ("table", 5):
                    if let time = number(1), let generation = number(2), let rows = number(3) {
                        tables.append(Table(time: time, generation: Int(generation), rows: Int(rows), tail: tail(4)))
                    }
                default:
                    break
                }
            }
        }

        // The longest the main thread took to answer from `start` to `end`; nil when no probe was asked then.
        func held(from start: Double, to end: Double) -> Double? {
            probes.filter { $0.answered >= start && $0.asked <= end }.map { $0.answered - $0.asked }.max()
        }
    }

    // Timed by the app's journal; FX-135 wants every step's main-thread stall under 250 ms.
    @MainActor
    func testTenThousandRowsChangeWithoutHoldingTheApp() throws {
        let bound = 1.0
        let stall = 0.25
        let folder = FileManager.default.temporaryDirectory.appending(path: "activity-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "journal.txt")
        // The whole journal stays with the result, whatever fails.
        addTeardownBlock {
            let attachment = XCTAttachment(contentsOfFile: file)
            attachment.lifetime = .keepAlways
            self.add(attachment)
        }
        app.terminate()
        app = UITestSupport.application()
        app.launchArguments += [
            "-TestActivityTrail", folder.appending(path: "trail").path, "-TestActivityRows", "10000",
            "-TestActivityTail", "5", "-TestActivityJournal", file.path,
        ]
        app.launch()
        let launched = Date.now.timeIntervalSince1970
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) { Journal(file).probes.contains { $0.asked > launched } },
            "no probe in \(file.path)")
        let window = UITestSupport.openAgents(app, section: "activity")
        let table = table()
        let rows = { (text: String) in table.cells.containing(UITestSupport.texts("==", text)).firstMatch }
        let calls = table.cells.containing(UITestSupport.texts("==", "input_actions"))
        let search = window.searchFields.firstMatch
        func searchText() -> String {
            let value = search.value as? String ?? ""
            return value == search.placeholderValue ? "" : value
        }
        func clearSearch() {
            search.click()
            search.typeKey("a", modifierFlags: .command)
            search.typeKey(.delete, modifierFlags: [])
        }
        // The needle is the oldest call: finding it reads every page, so the table holds every row once it clears.
        search.click()
        UITestSupport.paste("vm_needle", into: search)
        XCTAssertEqual(searchText(), "vm_needle")
        XCTAssertTrue(rows("vm_needle").waitForExistence(timeout: 120), "every page read")

        func attach(_ text: String, to activity: XCTActivity) {
            let attachment = XCTAttachment(string: text)
            attachment.lifetime = .keepAlways
            activity.add(attachment)
        }

        // `done` tells the table's line that shows the change; `shows` what the runner then finds in the table.
        func measure(
            _ step: String, change: () -> Void,
            done: @escaping (Journal.Table, Journal.Action, Journal) -> Bool = { table, action, _ in
                table.generation >= action.generation
            },
            shows: @escaping () -> Bool
        ) {
            XCTContext.runActivity(named: step) { activity in
                let started = Date.now.timeIntervalSince1970
                change()
                var found: (start: Double, shown: Journal.Table)?
                _ = UITestSupport.waitUntil(timeout: 30) {
                    let journal = Journal(file)
                    guard let action = journal.actions.first(where: { $0.time >= started }) else { return false }
                    let start = action.event >= started ? action.event : action.time
                    found = journal.tables.first { $0.time >= action.time && done($0, action, journal) }.map {
                        (start, $0)
                    }
                    return found != nil
                }
                guard let found else {
                    XCTFail("\(step): the journal shows no table after the action; the journal is attached")
                    return
                }
                let settled = found.shown.time + 1
                let answered = UITestSupport.waitUntil(timeout: 30) {
                    Journal(file).probes.contains { $0.asked > settled }
                }
                let held = Journal(file).held(from: found.start, to: settled)
                let took = found.shown.time - found.start
                attach(
                    "the table showed \(found.shown.rows) rows after \(Int(took * 1000)) ms; the main thread answered "
                        + "within " + (held.map { "\(Int($0 * 1000)) ms" } ?? "no probe"), to: activity)
                XCTAssertLessThan(took, bound, "\(step) took \(took) s")
                XCTAssertTrue(answered, "\(step): the main thread had not answered 30 s after")
                XCTAssertLessThan(held ?? .infinity, stall, "\(step) held the main thread \(held ?? .infinity) s")
                XCTAssertTrue(UITestSupport.waitUntil(timeout: 10, shows), "\(step): the table does not show it")
            }
        }
        measure(
            "search cleared, 1 to 10,000 rows", change: clearSearch,
            done: { table, action, _ in table.generation >= action.generation && table.rows >= 10_000 },
            shows: { searchText().isEmpty && calls.element(boundBy: 1).exists })
        let problems = window.checkBoxes["agents.activity.problems"]
        measure(
            "Problems Only on", change: { problems.click() },
            shows: { problems.value as? Int == 1 && rows("Refused").exists && !rows("OK").exists })
        measure(
            "Problems Only off", change: { problems.click() },
            shows: { problems.value as? Int == 0 && rows("OK").exists })
        let machines = window.menuButtons["agents.activity.machine"]
        machines.click()
        measure(
            "one machine", change: { machines.menuItems["fixture-a (deleted)"].click() },
            shows: { rows("fixture-a").exists && !rows("fixture-b").exists })
        machines.click()
        measure(
            "all machines", change: { machines.menuItems["All Machines"].click() },
            shows: { rows("fixture-b").exists })
        let from = window.menuButtons["agents.activity.from"]
        from.click()
        measure(
            "one client", change: { from.menuItems["“codex”"].click() },
            shows: { rows("“codex”, on the command line").exists && !rows("“claude-code”").exists })
        from.click()
        measure("everyone", change: { from.menuItems["Everyone"].click() }, shows: { rows("“claude-code”").exists })

        // Each tail call from its trail line to the table drawn with it, over 30 seconds.
        var last: Int?
        XCTContext.runActivity(named: "the tail, 5 calls a second for 30 seconds") { activity in
            let start = Date.now.timeIntervalSince1970
            Thread.sleep(forTimeInterval: 30)
            let end = Date.now.timeIntervalSince1970
            _ = UITestSupport.waitUntil(timeout: 30) { Journal(file).probes.contains { $0.asked > end + bound } }
            let journal = Journal(file)
            let written = journal.wrote.filter { $0.time >= start && $0.time <= end }
            let delays = written.map { call in
                journal.tables.first { $0.time >= call.time && ($0.tail ?? -1) >= call.call }.map {
                    $0.time - call.time
                }
                    ?? .infinity
            }
            let held = journal.held(from: start, to: end + bound)
            last = written.last?.call
            // A call never shown is infinite, which Int() would trap on.
            let ms = { (seconds: Double) in seconds.isFinite ? "\(Int(seconds * 1000)) ms" : "never" }
            attach(
                "\(written.count) calls, the slowest shown after \(delays.max().map(ms) ?? "-"); "
                    + "the main thread answered within " + (held.map(ms) ?? "no probe"),
                to: activity)
            XCTAssertGreaterThanOrEqual(written.count, 140, "the tail wrote \(written.count) calls in 30 s")
            XCTAssertLessThan(delays.max() ?? .infinity, bound, "a call of the tail showed after \(delays) s")
            XCTAssertLessThan(held ?? .infinity, stall, "the tail held the main thread \(held ?? .infinity) s")
        }
        let tail = try XCTUnwrap(last.map { "tail-\($0)" })
        search.click()
        UITestSupport.paste(tail, into: search)
        XCTAssertEqual(searchText(), tail)
        XCTAssertTrue(calls.firstMatch.waitForExistence(timeout: 10), "\(tail) in the table")
        clearSearch()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { searchText().isEmpty })
        XCTAssertTrue(calls.element(boundBy: 1).waitForExistence(timeout: 10))

        // Queried only once the check ended: the runner's queries would take the main thread themselves.
        let verifying = Date.now.timeIntervalSince1970
        window.buttons["agents.activity.verify"].click()
        XCTContext.runActivity(named: "the trail verified") { activity in
            var ended: Journal.Shown?
            _ = UITestSupport.waitUntil(timeout: 120) {
                ended = Journal(file).shown.first { $0.time >= verifying && $0.verification >= 2 }
                return ended != nil
            }
            let journal = Journal(file)
            let start = journal.actions.first { $0.time >= verifying }?.time ?? verifying
            let end = (ended?.time ?? Date.now.timeIntervalSince1970) + bound
            _ = UITestSupport.waitUntil(timeout: 30) { Journal(file).probes.contains { $0.asked > end } }
            let held = Journal(file).held(from: start, to: end)
            attach(
                "the main thread answered within " + (held.map { "\(Int($0 * 1000)) ms" } ?? "no probe"), to: activity)
            XCTAssertEqual(ended?.verification, 2, "the trail verified within 120 s")
            XCTAssertLessThan(held ?? .infinity, stall, "verifying held the main thread \(held ?? .infinity) s")
            XCTAssertTrue(app.descendants(matching: .any)["agents.verify.noProblem"].waitForExistence(timeout: 10))
        }
        app.sheets.firstMatch.buttons["Done"].click()
        let verification = app.descendants(matching: .any)["agents.verify"].firstMatch
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { !verification.exists })

        machines.click()
        machines.menuItems["Other Machine…"].click()
        let sheet = app.sheets.firstMatch
        let other = sheet.cells.containing(UITestSupport.texts("==", "fixture-b")).firstMatch
        XCTAssertTrue(other.waitForExistence(timeout: 20))
        other.click()
        measure(
            "another machine's records", change: { sheet.buttons["Show"].click() },
            shows: { rows("fixture-b").exists && !rows("fixture-a").exists })
        let header = table.buttons.matching(UITestSupport.texts("==", "Action")).firstMatch
        measure(
            "a column sort", change: { header.click() },
            shows: { rows("fixture-b").exists })
        // The range's load reads its first page again; the change is shown once that page is and the load ended.
        let range = window.popUpButtons["agents.activity.range"]
        let reading = window.staticTexts.matching(UITestSupport.texts("BEGINSWITH", "Reading the trail")).firstMatch
        range.click()
        measure(
            "a new range", change: { range.menuItems["Last Hour"].click() },
            done: { table, action, journal in
                journal.shown.contains { shown in
                    !shown.isLoading && shown.generation >= action.generation && shown.generation <= table.generation
                        && journal.pages.contains { $0 > action.time && $0 <= shown.time }
                }
            },
            shows: {
                range.value as? String == "Last Hour" && !reading.exists && rows("fixture-b").exists
                    && !rows("fixture-a").exists
            })
    }

    // Open and idle for a minute, the tail's waiting pages cost osmatesd under 1% of a core.
    @MainActor
    func testStaysQuietWhileOpen() throws {
        _ = UITestSupport.openAgents(app, section: "activity")
        _ = table()
        Thread.sleep(forTimeInterval: 5)
        let before = try UITestSupport.daemonCPUTime()
        Thread.sleep(forTimeInterval: 60)
        let used = try UITestSupport.daemonCPUTime() - before
        XCTAssertLessThan(used, 0.6, "osmatesd used \(used) s of CPU in 60 s")
    }
}
