import AppKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesInterface
import OSMatesPresentation
import OSMatesTesting
import Synchronization
import Testing

// Runs only with OSMATES_ACTIVITY_TIMING, which `make test` sets when running it alone (FX-135, ADR-0107 point 7).
@MainActor
@Suite(
    .serialized, .timeLimit(.minutes(5)),
    .enabled(if: ProcessInfo.processInfo.environment["OSMATES_ACTIVITY_TIMING"] != nil, "make test runs it alone"))
struct ActivityTableTimingTests {
    // Main-thread CPU time tells its own work from cores the Mac gave to other processes.
    final class MainThreadProbe: Sendable {
        struct Ping {
            var asked: Double
            var answered: Double
            var busy: Double
        }

        struct Held {
            var late: Double
            var busy: Double
            var pings: Int
        }

        private let pings = Mutex<[Ping]>([])
        private let running = Mutex(true)

        static var now: Double { ProcessInfo.processInfo.systemUptime }

        @MainActor
        init() {
            let main = mach_thread_self()
            Thread { [self] in
                while running.withLock({ $0 }) {
                    let asked = Self.now
                    let cpu = Self.cpuTime(of: main)
                    DispatchQueue.main.async {
                        let ping = Ping(asked: asked, answered: Self.now, busy: Self.cpuTime(of: main) - cpu)
                        self.pings.withLock { $0.append(ping) }
                    }
                    usleep(5000)
                }
            }
            .start()
        }

        func stop() {
            running.withLock { $0 = false }
        }

        // Late is infinite when no ping was answered.
        func held(from start: Double, to end: Double) -> Held {
            pings.withLock { pings in
                let within = pings.filter { $0.answered >= start && $0.asked <= end }
                return Held(
                    late: within.map { $0.answered - $0.asked }.max() ?? .infinity, busy: within.map(\.busy).max() ?? 0,
                    pings: within.count)
            }
        }

        // Until a ping asked after `end` is answered: the main queue answers in order, so every ping before it was.
        func drain(after end: Double) async throws {
            let deadline = Self.now + 30
            while pings.withLock({ $0.last.map { $0.asked <= end } ?? true }), Self.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
        }

        private static func cpuTime(of thread: thread_act_t) -> Double {
            var info = thread_basic_info()
            var count = mach_msg_type_number_t(MemoryLayout<thread_basic_info>.size / MemoryLayout<integer_t>.size)
            let result = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    thread_info(thread, thread_flavor_t(THREAD_BASIC_INFO), $0, &count)
                }
            }
            guard result == KERN_SUCCESS else { return 0 }
            let user = Double(info.user_time.seconds) + Double(info.user_time.microseconds) / 1_000_000
            return user + Double(info.system_time.seconds) + Double(info.system_time.microseconds) / 1_000_000
        }
    }

    // Calls before this one were made two hours before the rest, outside the last hour.
    static let recent = 9_700

    // Two hours back until the recent calls.
    final class Clock: Sendable {
        private let shift = Mutex<TimeInterval>(-2 * 60 * 60)

        var now: Date { Date.now.addingTimeInterval(shift.withLock { $0 }) }

        func catchUp() {
            shift.withLock { $0 = 0 }
        }
    }

    static let stall = 0.25

    static func words(_ held: MainThreadProbe.Held) -> String {
        "main thread late at most \(ms(held.late)), busy at most \(ms(held.busy)), \(held.pings) pings"
    }

    // A step never shown is infinite, which Int() would trap on.
    static func ms(_ seconds: Double) -> String {
        seconds.isFinite ? "\(Int(seconds * 1000)) ms" : "never"
    }
    static let shown = 1.0
    static let names = ["fixture-a", "fixture-b", "fixture-c"]
    static let actors = [
        AuditActor(kind: .agent, session: "500@1999999990", client: "claude-code", clientKind: "team"),
        AuditActor(kind: .cli, session: "600@1999999990", client: "codex"),
        AuditActor(kind: .app),
    ]

    let store = FakeAuditStore()
    let heads = FakeAuditHeads()
    let clock = Clock()
    let trail: AuditTrail
    let ids = names.map { _ in VirtualMachineID() }

    init() {
        let clock = clock
        trail = AuditTrail(
            store: store, heads: heads,
            identity: AuditTrail.Identity(build: "b", version: "1", processIdentifier: 1, account: "dat"),
            now: { clock.now })
    }

    // As the app's Debug trail has them: three machines and three callers in turn, every tenth call refused.
    func call(_ index: Int, _ id: String, tool: String = "input_actions") async throws {
        let machine = AuditMachine(id: ids[index % 3], name: Self.names[index % 3])
        let ticket = try await trail.begin(
            AuditCall(op: "perform", machine: machine), by: Self.actors[index % 3],
            tool: AuditToolCall(name: tool, call: id))
        await trail.end(ticket, index % 10 == 9 ? AuditOutcome(.refused, error: "notAllowed") : .ok, detail: [:])
    }

    static func rows(of listing: ActivityListing) -> ListingTable.Rows {
        let rows = listing.rows
        let changed: (after: Int, rows: IndexSet)? =
            switch listing.change {
            case .rows: nil
            case .contents(let indexes): (listing.after, indexes)
            }
        return ListingTable.Rows(
            generation: listing.generation, count: rows.count, changed: changed, id: { rows[$0].id },
            index: { listing.index(of: $0) },
            cell: { index, column in
                let row = rows[index]
                return switch ActivitySort.Key(rawValue: column) {
                case .time: .text(row.time?.formatted(date: .abbreviated, time: .standard) ?? "")
                case .machine: .text(row.machine?.name ?? "")
                case .from: .text(row.actor?.client ?? row.actor?.kind.rawValue ?? "")
                case .action: .text(row.tool?.name ?? row.op ?? "")
                case .outcome:
                    .symbol("checkmark.circle", text: "\(row.outcome.map { "\($0)" } ?? "")", isProblem: row.isProblem)
                case nil: .text("")
                }
            },
            label: { index in rows[index].tool?.name ?? "" })
    }

    @Test func tenThousandRowsChangeWithoutHoldingTheMainThread() async throws {
        await trail.open()
        for index in 0..<10_000 {
            if index == Self.recent {
                clock.catchUp()
            }
            try await call(index, String(index), tool: index == 0 ? "vm_needle" : "input_actions")
        }
        let trail = trail
        let reader = AuditReader(
            store: store, heads: heads, snapshot: { await trail.snapshot() }, poll: .milliseconds(20))
        let supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(),
            library: .fake(store: FakeMachineStore()), hostNetwork: FakeHostNetwork(),
            processes: FakeProcessMonitor(), processIdentifier: 1, version: "1")
        let model = ActivityModel(
            audit: reader, machines: supervisor, recordings: RecordingReader(store: FakeRecordingStore()),
            timing: ActivityModel.Timing(tail: .seconds(5)))
        model.filter.range = .all
        await model.load()

        let columns = ActivitySort.Key.allCases.map {
            ListingTable.Column(id: $0.rawValue, title: $0.rawValue, minimumWidth: 80, width: 160)
        }
        let table = ListingTable(columns: columns, sortedBy: "time", ascending: false, autosaveName: nil)
        table.rowShown = { index in Task { await model.rowShown(at: index) } }
        table.sorted = { column, ascending in
            if let key = ActivitySort.Key(rawValue: column) {
                model.sort = ActivitySort(key, ascending: ascending)
            }
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700), styleMask: [.borderless], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = table.scrollView
        defer { window.close() }
        let probe = MainThreadProbe()
        defer { probe.stop() }
        var report: [String] = []

        // As SwiftUI calls updateNSView for each change it shows, then the window's layout and display.
        func update() {
            table.show(Self.rows(of: model.listing))
            window.layoutIfNeeded()
            window.displayIfNeeded()
        }
        // The rows an XCUITest snapshot reads, which makes the table's views for them.
        func readAccessibility() {
            for row in (table.tableView.accessibilityChildren() ?? []).prefix(1_000) {
                _ = (row as? NSAccessibilityProtocol)?.accessibilityChildren()
            }
        }
        // Once every ping asked until `end` was answered: at least one, the slowest within 250 ms.
        func measure(_ name: String, from start: Double, to end: Double) async throws -> MainThreadProbe.Held {
            try await probe.drain(after: end)
            let held = probe.held(from: start, to: end)
            #expect(held.pings > 0, "\(name): the main thread answered no ping")
            #expect(held.late < Self.stall, "\(name) held the main thread \(Self.ms(held.late))")
            return held
        }
        // From the change, which it returns the time of, to a second after the table showed it.
        @discardableResult
        func step(_ name: String, _ change: () -> Void, until done: () -> Bool) async throws -> Double {
            update()
            readAccessibility()
            // The client's own read is its cost, not the step's.
            try await Task.sleep(for: .milliseconds(20))
            let start = MainThreadProbe.now
            change()
            var shownAt: Double?
            while MainThreadProbe.now < start + 30 {
                update()
                if model.listing.generation == model.newestListing, table.tableView.numberOfRows == model.rows.count,
                    done()
                {
                    shownAt = MainThreadProbe.now
                    break
                }
                try await Task.sleep(for: .milliseconds(5))
            }
            let shown = (shownAt ?? .infinity) - start
            let settled = (shownAt ?? MainThreadProbe.now) + 1
            while MainThreadProbe.now < settled {
                update()
                try await Task.sleep(for: .milliseconds(5))
            }
            let held = try await measure(name, from: start, to: settled)
            report.append("\(name): \(model.rows.count) rows shown after \(Self.ms(shown)), " + Self.words(held))
            #expect(shown < Self.shown, "\(name) showed after \(Self.ms(shown))")
            return start
        }

        model.filter.search = "vm_needle"
        await model.fill()
        try await step("search for the oldest call", {}, until: { model.rows.count == 1 && !model.hasMore })
        try await step("search cleared", { model.filter.search = "" }, until: { model.rows.count > 10_000 })
        try await step("Problems Only on", { model.filter.problemsOnly = true }, until: { model.rows.count == 1_000 })
        try await step("Problems Only off", { model.filter.problemsOnly = false }, until: { model.rows.count > 10_000 })
        try await step(
            "one machine", { model.show(machine: ids[0], names: [Self.names[0]]) },
            until: { model.rows.count == 3_334 })
        try await step("all machines", { model.filter.machine = nil }, until: { model.rows.count > 10_000 })
        try await step("one client", { model.filter.from = .client("codex") }, until: { model.rows.count == 3_333 })
        try await step("everyone", { model.filter.from = .everyone }, until: { model.rows.count > 10_000 })

        // The tail: 5 calls a second for 30 seconds, each shown on top within a second.
        let tail = Task { await model.tail() }
        defer { tail.cancel() }
        try await Task.sleep(for: .milliseconds(200))
        let written = Mutex<[Double]>([])
        let writing = Task {
            for index in 0..<150 {
                try await call(10_000 + index, "tail-\(index)")
                written.withLock { $0.append(MainThreadProbe.now) }
                try await Task.sleep(for: .milliseconds(200))
            }
        }
        let tailStart = MainThreadProbe.now
        var shownAt: [Double] = []
        while shownAt.count < 150, MainThreadProbe.now < tailStart + 45 {
            update()
            if let top = model.rows.first?.tool?.call, top.hasPrefix("tail-"), let index = Int(top.dropFirst(5)),
                table.tableView.numberOfRows == model.rows.count
            {
                let now = MainThreadProbe.now
                while shownAt.count <= index {
                    shownAt.append(now)
                }
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        try await writing.value
        let tailEnd = MainThreadProbe.now
        let delays = zip(shownAt, written.withLock { $0 }).map { $0 - $1 }
        let next = shownAt.count
        let tailHeld = try await measure("the tail", from: tailStart, to: tailEnd)
        report.append(
            "the tail, 5 calls a second for 30 s: \(next) of 150 shown, the slowest after "
                + "\(Self.ms(delays.max() ?? 0)), " + Self.words(tailHeld))
        #expect(next == 150, "\(next) of 150 tail calls shown")
        #expect((delays.max() ?? 0) < Self.shown, "a tail call showed after \(Self.ms(delays.max() ?? 0))")
        tail.cancel()

        // The sheet shows at once, and the main thread stays free until the whole trail is checked.
        var verifying: Task<Void, Never>?
        let verifyStart = try await step(
            "Verify Trail", { verifying = Task { await model.verify() } }, until: { model.verification != nil })
        var verified: Double?
        while verified == nil, MainThreadProbe.now < verifyStart + 60 {
            update()
            if case .checking? = model.verification {
                try await Task.sleep(for: .milliseconds(5))
            } else {
                verified = MainThreadProbe.now
            }
        }
        if verified == nil {
            verifying?.cancel()
        }
        await verifying?.value
        switch model.verification {
        case .done(let result)?:
            #expect(result.problems.isEmpty, "the trail has problems: \(result.problems)")
        case .failed(let error)?:
            Issue.record("Verify Trail failed: \(error)")
        default:
            Issue.record("the trail was not verified within 60 s")
        }
        let verifyEnd = verified ?? MainThreadProbe.now
        let verifyHeld = try await measure("verifying", from: verifyStart, to: verifyEnd)
        report.append("the trail verified after \(Self.ms(verifyEnd - verifyStart)), " + Self.words(verifyHeld))
        try await step(
            "a column sort", { table.tableView.sortDescriptors = [NSSortDescriptor(key: "action", ascending: true)] },
            until: { model.sort == ActivitySort(.action, ascending: true) })
        try await step("newest first again", { model.sort = .newestFirst }, until: { true })
        let other = try #require(try await model.otherMachines().first { $0.id == ids[1] })
        try await step(
            "another machine's records", { model.show(machine: other.id, names: Set(other.names)) },
            until: { model.rows.allSatisfy { $0.machine?.id == ids[1] } })
        // The range's load shows the machine's calls of the last hour and no older one.
        let lastHour = Set(
            (Self.recent..<10_000).filter { $0 % 3 == 1 }.map(String.init)
                + (0..<150).filter { (10_000 + $0) % 3 == 1 }.map { "tail-\($0)" })
        var loading: Task<Void, Never>?
        try await step(
            "a new range",
            {
                model.filter.range = .lastHour
                loading = Task { await model.load() }
            },
            until: {
                !model.isLoading && model.rows.count == lastHour.count
                    && Set(model.rows.compactMap(\.tool?.call)) == lastHour
            })
        await loading?.value

        if let path = ProcessInfo.processInfo.environment["OSMATES_ACTIVITY_TIMING"] {
            try report.joined(separator: "\n").write(toFile: path, atomically: true, encoding: .utf8)
        }
    }
}
