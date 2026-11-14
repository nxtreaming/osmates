import AppKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import SwiftUI
import Synchronization
import Testing

@testable import OSMatesInterface
@testable import OSMatesPresentation

// Runs only with OSMATES_ACTIVITY_TIMING, which `make test` sets when running it alone (ADR-0107 point 7).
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
        "main thread late at most \(ms(held.late)), busy at most \(ms(held.busy)), \(held.pings) pings, \(load)"
    }

    // The 250 ms is the product's bound (ADR-0107 point 7), on the wall clock, which other processes on the Mac's cores
    // move too: each step says the load it ran under.
    static var load: String {
        var averages = [Double](repeating: 0, count: 3)
        guard getloadavg(&averages, 3) == 3 else { return "load unknown" }
        return String(format: "load %.1f %.1f %.1f", averages[0], averages[1], averages[2])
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
            #expect(held.late < Self.stall, "\(name) held the main thread \(Self.ms(held.late)), \(Self.load)")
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

        try await step(
            "a column sort", { table.tableView.sortDescriptors = [NSSortDescriptor(key: "action", ascending: true)] },
            until: { model.sort == ActivitySort(.action, ascending: true) })
        try await step("newest first again", { model.sort = .newestFirst }, until: { true })
        let other = try #require(model.machines.choices.first { $0.id == ids[1] })
        try await step(
            "another machine's records", { model.machineChoice = other },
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

    // Beside the table's report, as activity-timing-<name>.txt.
    func write(_ report: [String], as name: String) {
        guard let path = ProcessInfo.processInfo.environment["OSMATES_ACTIVITY_TIMING"] else { return }
        let file = URL(filePath: path)
        let named = file.deletingPathExtension().path(percentEncoded: false) + "-\(name).txt"
        try? report.joined(separator: "\n").write(toFile: named, atomically: true, encoding: .utf8)
    }

    // A record of each of `count` throwaway clones, made, used and deleted two hours before, as a run of the guest
    // tests leaves them: 1,168 of the 1,504 machines of the trail this measure comes from.
    func clones(_ count: Int) async throws -> [VirtualMachineID] {
        await trail.open()
        var made: [MachineConfiguration] = []
        for index in 0..<count {
            let clone = MachineConfiguration(
                name: "run-\(index)-clone", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30, network: nil,
                account: GuestAccount(user: "runner"), isEphemeral: true)
            trail.note(
                .event(
                    VirtualMachineEvent(
                        sequence: 1, machine: clone.id, name: clone.name, date: clock.now, kind: .created), clone))
            made.append(clone)
        }
        try await written(UInt64(count) + 1)
        for clone in made {
            let ticket = try await trail.begin(
                AuditCall(op: "exec", machine: AuditMachine(id: clone.id, name: clone.name)), by: Self.actors[0],
                tool: AuditToolCall(name: "vm_exec", call: clone.name))
            await trail.end(ticket, .ok, detail: [:])
        }
        let before = await trail.snapshot().head?.seq ?? 0
        for clone in made {
            trail.note(
                .event(
                    VirtualMachineEvent(
                        sequence: 2, machine: clone.id, name: clone.name, date: clock.now, kind: .deleted), nil))
        }
        try await written(before + UInt64(count))
        return made.map(\.id)
    }

    // Notes are written on a task of their own.
    func written(_ records: UInt64) async throws {
        let deadline = ContinuousClock.now + .seconds(60)
        while (await trail.snapshot().head?.seq ?? 0) < records, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require((await trail.snapshot().head?.seq ?? 0) >= records)
    }

    // Activity opens over a trail of 1,500 deleted clones and the last hour's 1,500 calls on the library's three
    // machines: the section itself, as the library's detail shows it, under its toolbar's pickers, each step under the
    // main thread's bound. Opening lists the library's machines and those of the loaded rows only; Range All with a
    // search that keeps nothing then loads every clone's rows into the Machine picker, and a search a key at a time
    // leaves the picker as it is.
    @Test func opensOverFifteenHundredTrailMachinesWithoutHoldingTheMainThread() async throws {
        let clones = try await clones(1_500)
        clock.catchUp()
        let supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(),
            library: .fake(store: FakeMachineStore()), hostNetwork: FakeHostNetwork(),
            processes: FakeProcessMonitor(), processIdentifier: 1, version: "1")
        var library: [VirtualMachineID] = []
        for name in Self.names {
            library.append(
                try await supervisor.createMachine(
                    MachineRequest(name: name, image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30)
                ).id)
        }
        for index in 0..<1_500 {
            let machine = AuditMachine(id: library[index % 3], name: Self.names[index % 3])
            let ticket = try await trail.begin(
                AuditCall(op: "perform", machine: machine), by: Self.actors[index % 3],
                tool: AuditToolCall(name: "input_actions", call: "today-\(index)"))
            await trail.end(ticket, .ok, detail: [:])
        }
        let trail = trail
        let reader = AuditReader(
            store: store, heads: heads, snapshot: { await trail.snapshot() }, machines: trail.machines,
            poll: .milliseconds(20))
        let model = ActivityModel(
            audit: reader, machines: supervisor, recordings: RecordingReader(store: FakeRecordingStore()),
            words: ActivityWords.rowWords)
        model.filter.range = .lastHour
        let stage = ActivityStage()
        let host = NSHostingView(rootView: ActivityStageView(model: model, stage: stage))
        host.sizingOptions = []
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700), styleMask: [.borderless], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        host.frame = NSRect(x: 0, y: 0, width: 1000, height: 700)
        window.contentView = host
        defer { window.close() }
        let probe = MainThreadProbe()
        defer { probe.stop() }
        var report: [String] = []

        func update() {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
        }
        func step(_ name: String, _ change: () -> Void, until done: () -> Bool) async throws {
            update()
            try await Task.sleep(for: .milliseconds(20))
            let start = MainThreadProbe.now
            change()
            var shownAt: Double?
            while MainThreadProbe.now < start + 60 {
                update()
                if model.listing.generation == model.newestListing, done() {
                    shownAt = MainThreadProbe.now
                    break
                }
                try await Task.sleep(for: .milliseconds(5))
            }
            let settled = (shownAt ?? MainThreadProbe.now) + 1
            while MainThreadProbe.now < settled {
                update()
                try await Task.sleep(for: .milliseconds(5))
            }
            try await probe.drain(after: settled)
            let held = probe.held(from: start, to: settled)
            let shown = (shownAt ?? .infinity) - start
            report.append(
                "\(name): \(model.rows.count) rows, \(model.machines.choices.count) choices, shown after "
                    + "\(Self.ms(shown)), " + Self.words(held))
            #expect(held.pings > 0, "\(name): the main thread answered no ping")
            #expect(held.late < Self.stall, "\(name) held the main thread \(Self.ms(held.late)), \(Self.load)")
            #expect(shownAt != nil, "\(name) never showed")
        }

        // Each opening's own load shows once its first page made a listing, which holds 500 of the hour's calls, more
        // than a table's first screen asks for.
        var asked = model.newestListing
        let opened = { model.newestListing > asked && !model.isLoading && model.rows.count >= 500 }
        try await step("open", { stage.opened += 1 }, until: opened)
        #expect(model.machines.choices.count == 4, "\(model.machines.choices.count) choices")
        #expect(clones.allSatisfy { !model.machines.lists($0) })
        asked = model.newestListing
        try await step("open again", { stage.opened += 1 }, until: opened)
        #expect(model.machines.choices.count == 4, "\(model.machines.choices.count) choices")
        for (index, text) in ["t", "to", "tod", "toda", "today"].enumerated() {
            try await step("search, key \(index + 1)", { model.filter.search = text }, until: { true })
        }
        try await step(
            "Show Agent Activity on a machine", { model.navigate(to: library[1]) },
            until: { !model.rows.isEmpty && model.rows.allSatisfy { $0.machine?.id == library[1] } })
        try await step(
            "Other Machine…", { stage.isChoosingOther = true },
            until: {
                if case .read(let machines)? = model.otherMachines { machines.count == 1_503 } else { false }
            })
        stage.isChoosingOther = false
        update()

        // Every page back to the trail's start, each that names more clones making the picker again.
        try await step(
            "Range All, a search that keeps nothing",
            {
                model.navigate(to: nil)
                model.filter.search = "no-such-word"
                model.filter.range = .all
            }, until: { model.records >= 9_000 && !model.isLoading && !model.hasMore && model.rows.isEmpty })
        #expect(model.machines.choices.count == 1_504, "\(model.machines.choices.count) choices")
        for (index, text) in ["r", "ru", "run", "run-", "run-7"].enumerated() {
            try await step("Range All, search key \(index + 1)", { model.filter.search = text }, until: { true })
        }
        #expect(model.machines.choices.count == 1_504, "\(model.machines.choices.count) choices")
        write(report, as: "open")
    }

    // auditMachines over a trail of over a hundred files answers from the writer's index and reads no file.
    @Test func auditMachinesOverManyFilesAnswersFromTheIndex() async throws {
        let clock = clock
        let small = AuditTrail(
            store: store, heads: heads,
            identity: AuditTrail.Identity(build: "b", version: "1", processIdentifier: 1, account: "dat"),
            retention: AuditRetention(fileSize: 16 << 10), now: { clock.now })
        await small.open()
        for index in 0..<1_500 {
            let clone = MachineConfiguration(
                name: "run-\(index)-clone", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30, network: nil,
                account: GuestAccount(user: "runner"), isEphemeral: true)
            small.note(
                .event(
                    VirtualMachineEvent(
                        sequence: 1, machine: clone.id, name: clone.name, date: clock.now, kind: .created),
                    clone))
            let ticket = try await small.begin(
                AuditCall(op: "exec", machine: AuditMachine(id: clone.id, name: clone.name)),
                by: Self.actors[index % 3], tool: AuditToolCall(name: "vm_exec", call: "\(index)"))
            await small.end(ticket, .ok, detail: [:])
            small.note(
                .event(
                    VirtualMachineEvent(
                        sequence: 2, machine: clone.id, name: clone.name, date: clock.now, kind: .deleted),
                    nil))
        }
        // The notes are written on a task of their own: until the trail stops growing.
        var head: UInt64 = 0
        var steady = 0
        while steady < 4 {
            try await Task.sleep(for: .milliseconds(50))
            let now = await small.snapshot().head?.seq ?? 0
            steady = now == head ? steady + 1 : 0
            head = now
        }
        let files = store.names.count
        #expect(files > 100, "\(files) files")
        let reader = AuditReader(
            store: store, heads: heads, snapshot: { await small.snapshot() }, machines: small.machines)
        store.resetReads()
        let start = ContinuousClock.now
        let machines = try await reader.auditMachines()
        let took = ContinuousClock.now - start
        #expect(store.bytesRead.isEmpty, "read \(store.bytesRead.count) files")
        #expect(machines.count == 1_500 && machines.allSatisfy { $0.deleted != nil && $0.records == 3 })
        #expect(took < .milliseconds(250), "answered after \(took)")
        write(
            ["auditMachines over \(head) records in \(files) files: \(machines.count) machines after \(took)"],
            as: "machines")
    }

    // A filter that keeps nothing pages a range to its cap: each of 100,000 records is filtered once, and no step of it
    // holds the main thread.
    @Test func pagingToTheCapWithAFilterThatKeepsNothingIsLinear() async throws {
        await trail.open()
        clock.catchUp()
        for index in 0..<50_100 {
            try await call(index, String(index))
        }
        let trail = trail
        let reader = AuditReader(
            store: store, heads: heads, snapshot: { await trail.snapshot() }, machines: trail.machines)
        let supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(),
            library: .fake(store: FakeMachineStore()), hostNetwork: FakeHostNetwork(),
            processes: FakeProcessMonitor(), processIdentifier: 1, version: "1")
        let model = ActivityModel(
            audit: reader, machines: supervisor, recordings: RecordingReader(store: FakeRecordingStore()))
        model.filter.range = .all
        model.filter.search = "no-such-word"
        let probe = MainThreadProbe()
        defer { probe.stop() }
        let start = MainThreadProbe.now
        await model.load()
        let end = MainThreadProbe.now
        try await probe.drain(after: end)
        let held = probe.held(from: start, to: end)
        #expect(model.isCapped && model.records == 100_000 && model.rows.isEmpty)
        #expect(model.listingRowsRead == model.loadedRows, "\(model.listingRowsRead) rows read for \(model.loadedRows)")
        #expect(held.late < Self.stall, "paging held the main thread \(Self.ms(held.late)), \(Self.load)")
        write(
            [
                "paging to the cap, a filter that keeps nothing: \(model.loadedRows) rows, \(model.listingRowsRead) "
                    + "read, after \(Self.ms(end - start)), " + Self.words(held)
            ], as: "paging")
    }
}

// What the open test shows: Activity once opened, again for each opening, and the Other Machine… sheet's view over it.
@MainActor
@Observable
private final class ActivityStage {
    var opened = 0
    var isChoosingOther = false
}

// The section as the library's detail shows it, under its toolbar's pickers in a row, as the screenshots draw them:
// a window's toolbar does not draw here.
private struct ActivityStageView: View {
    let model: ActivityModel
    let stage: ActivityStage

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                ActivityRangePicker()
                ActivityMachinePicker(isChoosingOther: .constant(false))
                ActivityFromPicker()
            }
            .labelsHidden()
            if stage.opened > 0 {
                ActivityView(isInspectorShown: .constant(false))
                    .id(stage.opened)
                    .overlay {
                        if stage.isChoosingOther {
                            OtherMachineView(model: model) {}
                                .background(.background)
                        }
                    }
            }
        }
        .environment(model)
        .environment(\.agentsHandlers, AgentsHandlers())
    }
}
