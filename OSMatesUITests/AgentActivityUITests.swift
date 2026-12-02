import Foundation
import XCTest

// Activity: an agent's calls shown live with their outcomes and filters, a deleted machine chosen from Other Machine…,
// All Sessions, navigation that keeps the range, Verify Trail…, and an idle open section that costs osmatesd nothing
// (ADR-0107 point 7).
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
        let row = table.cells.containing(UITestSupport.texts("==", Self.input)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 3), "the tail shows the call within 3 seconds")
        XCTAssertLessThan(Date.now.timeIntervalSince(start), 3.5)

        // Settings, narrower than the Agents window, takes the key window and leaves the table showing.
        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(SettingsUITestSupport.sidebar(of: app).waitForExistence(timeout: 10))
        try session.call("input_actions", ["vm": name, "actions": [["action": "mouse_move", "x": 20, "y": 20]]])
        let calls = table.cells.containing(UITestSupport.texts("==", Self.input))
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
        UITestSupport.choose(name, in: UITestSupport.activityMachine(in: window))
        XCTAssertTrue(otherRow.waitForNonExistence(timeout: 5), "the other machine's call goes")
        XCTAssertTrue(row.exists, "the machine's own call stays")

        // The runner's CLI names an agent client; a person's own shell would read "You, on the command line".
        let command = table.cells.containing(UITestSupport.texts("ENDSWITH", ", on the command line")).firstMatch
        XCTAssertTrue(command.waitForExistence(timeout: 10), "vm start, from the command line")
        let from = UITestSupport.activityFrom(in: window)
        UITestSupport.choose("Agents", in: from)
        XCTAssertTrue(command.waitForExistence(timeout: 5), "the runner's command stays with the agents")
        XCTAssertTrue(row.exists, "the agent's call stays")
        UITestSupport.choose("You", in: from)
        XCTAssertTrue(command.waitForNonExistence(timeout: 5), "the runner's command is not yours")
        XCTAssertTrue(row.waitForNonExistence(timeout: 5), "the agent's call is not yours")
        UITestSupport.choose("Agents", in: from)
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

    // The Action column's words for the calls these tests make.
    static let input = "Use the keyboard and pointer"

    @MainActor
    private func trailFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "activity-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    // A throwaway clone deleted two days ago, whose records lie under 1,500 of today's: the picker lists only the
    // machines of the loaded rows, Other Machine… lists it, and its records show once the range reaches them.
    @MainActor
    func testKeepsADeletedMachine() throws {
        app.terminate()
        app = UITestSupport.launch(trail: try trailFolder(), rows: 1_500, deleted: "fixture-clone")
        let window = UITestSupport.openAgents(app, section: "activity")
        let table = table()
        let clone = table.cells.containing(UITestSupport.texts("==", "fixture-clone")).firstMatch
        XCTAssertTrue(
            table.cells.containing(UITestSupport.texts("==", "fixture-a")).firstMatch.waitForExistence(timeout: 20))
        XCTAssertFalse(clone.exists, "Today holds none of its records")

        let machines = UITestSupport.activityMachine(in: window)
        XCTAssertTrue(machines.waitForExistence(timeout: 10))
        machines.click()
        XCTAssertTrue(machines.menuItems["Other Machine…"].waitForExistence(timeout: 10))
        XCTAssertFalse(machines.menuItems["fixture-clone"].exists, "no loaded row names it")
        machines.menuItems["Other Machine…"].click()
        let sheet = app.descendants(matching: .any)["agents.activity.otherMachines"].firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 10))
        let list = sheet.tables["agents.activity.otherMachines.table"]
        let listed = list.cells.containing(UITestSupport.texts("==", "fixture-clone")).firstMatch
        XCTAssertTrue(listed.waitForExistence(timeout: 20), "osmatesd lists the trail's machines")
        // Too few machines for the search field: the list takes the focus.
        XCTAssertTrue(
            UITestSupport.hasFocus(list, in: app), "the focus is on \(UITestSupport.focusDescription(in: app))")
        listed.click()
        sheet.buttons["agents.activity.otherMachines.show"].click()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
        XCTAssertEqual(UITestSupport.chosen(in: machines), "fixture-clone")
        // Today's other rows are loaded, so the filter finds no result rather than an empty range.
        XCTAssertTrue(
            app.descendants(matching: .any)["agents.activity.noResults"].waitForExistence(timeout: 20),
            "nothing of it today")
        XCTAssertFalse(clone.exists)

        UITestSupport.choose("All", in: UITestSupport.activityRange(in: window))
        XCTAssertTrue(clone.waitForExistence(timeout: 30), "its records, past the first page")
        XCTAssertTrue(table.cells.containing(UITestSupport.texts("==", "Created")).firstMatch.exists)
        XCTAssertTrue(table.cells.containing(UITestSupport.texts("==", "Deleted")).firstMatch.exists)
        XCTAssertEqual(UITestSupport.chosen(in: machines), "fixture-clone", "the range keeps the machine")
        try UITestSupport.audit(app)
    }

    // Show This Session narrows to one session; All Sessions clears that alone.
    @MainActor
    func testAllSessionsClearsTheSessionAlone() throws {
        app.terminate()
        app = UITestSupport.launch(trail: try trailFolder(), rows: 30)
        let window = UITestSupport.openAgents(app, section: "activity")
        let table = table()
        let problems = window.checkBoxes["agents.activity.problems"]
        problems.click()
        XCTAssertEqual(problems.value as? Int, 1)
        let search = window.searchFields.firstMatch
        search.click()
        UITestSupport.paste("refused", into: search)
        // Calls 9 and 19 of the Debug trail: an agent's session and a command's.
        let agent = table.cells.containing(UITestSupport.texts("==", "claude-code")).firstMatch
        let command = table.cells.containing(UITestSupport.texts("==", "codex, on the command line")).firstMatch
        XCTAssertTrue(agent.waitForExistence(timeout: 20))
        XCTAssertTrue(command.waitForExistence(timeout: 10))

        agent.rightClick()
        app.menuItems["Show This Session"].click()
        let allSessions = window.buttons["agents.activity.allSessions"]
        XCTAssertTrue(allSessions.waitForExistence(timeout: 10), "All Sessions shows with a session filter")
        XCTAssertTrue(command.waitForNonExistence(timeout: 10), "another session's call goes")
        XCTAssertTrue(agent.exists)

        allSessions.click()
        XCTAssertTrue(allSessions.waitForNonExistence(timeout: 10))
        XCTAssertTrue(command.waitForExistence(timeout: 10), "every session's calls again")
        XCTAssertEqual(problems.value as? Int, 1, "Problems Only stays")
        XCTAssertEqual(UITestSupport.searchText(search), "refused", "the search stays")
        XCTAssertEqual(UITestSupport.chosen(in: UITestSupport.activityRange(in: window)), "Today")
        XCTAssertEqual(UITestSupport.chosen(in: UITestSupport.activityMachine(in: window)), "All Machines")
        try UITestSupport.audit(app)
    }

    // Machine > Show Agent Activity keeps the range the person chose and starts the rest afresh for the machine.
    @MainActor
    func testNavigationKeepsTheRange() throws {
        let name = try machine()
        let window = UITestSupport.openAgents(app, section: "activity")
        _ = table()
        UITestSupport.choose("Last 7 Days", in: UITestSupport.activityRange(in: window))
        UITestSupport.choose("Agents", in: UITestSupport.activityFrom(in: window))
        let problems = window.checkBoxes["agents.activity.problems"]
        problems.click()
        let search = window.searchFields.firstMatch
        search.click()
        UITestSupport.paste("vm_info", into: search)

        let row = app.row(name)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.click()
        let menu = app.menuBars.menuBarItems["Machine"]
        menu.click()
        menu.menuItems["Show Agent Activity"].click()
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) { UITestSupport.sidebarRow("activity", in: self.app).isSelected })
        _ = table()
        XCTAssertEqual(UITestSupport.chosen(in: UITestSupport.activityRange(in: window)), "Last 7 Days")
        XCTAssertEqual(UITestSupport.chosen(in: UITestSupport.activityMachine(in: window)), name)
        XCTAssertEqual(UITestSupport.chosen(in: UITestSupport.activityFrom(in: window)), "Everyone")
        XCTAssertEqual(problems.value as? Int, 0)
        XCTAssertEqual(UITestSupport.searchText(window.searchFields.firstMatch), "")
        try UITestSupport.audit(app)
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
                case ("shown", 6):
                    if let time = number(1), let generation = number(2), let rows = number(3) {
                        shown.append(
                            Shown(time: time, generation: Int(generation), rows: Int(rows), isLoading: fields[5] == "1")
                        )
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

    // The app's journal measures stalls against the 250 ms limit (ADR-0107 point 7).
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
        let calls = table.cells.containing(UITestSupport.texts("==", Self.input))
        let search = window.searchFields.firstMatch
        func searchText() -> String {
            UITestSupport.searchText(search)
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
        let machines = UITestSupport.activityMachine(in: window)
        machines.click()
        measure(
            "one machine", change: { machines.menuItems["fixture-a"].click() },
            shows: { rows("fixture-a").exists && !rows("fixture-b").exists })
        machines.click()
        measure(
            "all machines", change: { machines.menuItems["All Machines"].click() },
            shows: { rows("fixture-b").exists })
        let from = UITestSupport.activityFrom(in: window)
        from.click()
        measure(
            "one client", change: { from.menuItems["codex"].click() },
            shows: { rows("codex, on the command line").exists && !rows("claude-code").exists })
        from.click()
        measure("everyone", change: { from.menuItems["Everyone"].click() }, shows: { rows("claude-code").exists })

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

        machines.click()
        measure(
            "another machine's records", change: { machines.menuItems["fixture-b"].click() },
            shows: { rows("fixture-b").exists && !rows("fixture-a").exists })
        let header = table.buttons.matching(UITestSupport.texts("==", "Action")).firstMatch
        measure(
            "a column sort", change: { header.click() },
            shows: { rows("fixture-b").exists })
        // The range's load reads its first page again; the change is shown once that page is and the load ended.
        let range = UITestSupport.activityRange(in: window)
        let reading = window.descendants(matching: .any).matching(
            UITestSupport.texts("BEGINSWITH", "Reading the trail")
        )
        .firstMatch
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

    // Verify Trail… checks the whole trail, whatever the filters show, and says what it checked; the result is the
    // command line's (ADR-0098 point 11).
    @MainActor
    func testVerifyTrailChecksTheWholeTrail() throws {
        let name = try machine()
        try UITestSupport.osmates("vm", "info", name)
        let window = UITestSupport.openAgents(app, section: "activity")
        _ = table()
        UITestSupport.choose("Last Hour", in: UITestSupport.activityRange(in: window))
        let verify = window.buttons["agents.activity.verify"]
        XCTAssertTrue(verify.waitForExistence(timeout: 10))
        verify.click()

        let sheet = app.descendants(matching: .any)["agents.verify"].firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 10))
        let result = sheet.descendants(matching: .any)["agents.verify.result"].firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 120), "osmatesd checks every record")
        // The command line exits 1 when its check finds a problem.
        let clean = (try? UITestSupport.osmates("audit", "verify")) != nil
        XCTAssertEqual(
            sheet.descendants(matching: .any)["agents.verify.noProblem"].exists, clean, "as the command line says")
        XCTAssertTrue(result.staticTexts["Heads Matched"].exists)
        try UITestSupport.audit(app)
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5), "Escape closes it")

        verify.click()
        XCTAssertTrue(sheet.waitForExistence(timeout: 10))
        sheet.buttons["agents.verify.done"].click()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5), "Done closes it")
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
