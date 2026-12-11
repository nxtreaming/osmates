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
    // Splits each ping's wait into the main thread's CPU time, its waits on something else and its waits for a core.
    final class MainThreadProbe: Sendable {
        struct Ping {
            var asked: Double
            // The ping's sample, or the answer to the ping before it when that came later, as when the sampling thread
            // was preempted between its sample and its ping: the main thread was at its queue then.
            var waitedFrom: Double
            var answered: Double
            var busy: Double
            var blocked: Double
            var uninterruptible: Double
            var starvedBefore: Double
            var sampledAfter: Double
        }

        struct Held {
            var late: Double
            var busy: Double
            var blocked: Double
            var uninterruptible: Double
            var own: Double
            var pings: Int
            var sampledEvery: Double
        }

        struct Sample {
            var at: Double
            var cpu: Double
            var state: Int32

            var isWaiting: Bool { state == TH_STATE_WAITING || state == TH_STATE_UNINTERRUPTIBLE }
        }

        private struct Mark {
            var sample: Sample
            var blocked: UInt64
            var uninterruptible: UInt64
        }

        private let pings = Mutex<[Ping]>([])
        private let lastAnswer = Mutex<Mark?>(nil)
        private let running = Atomic(true)
        private let answered = Atomic(-1)
        private let constrained = Atomic(false)
        // Nanoseconds since the probe began, atomics as a lock the main thread waited for would count.
        private let blocked = Atomic<UInt64>(0)
        private let uninterruptible = Atomic<UInt64>(0)

        static var now: Double { ProcessInfo.processInfo.systemUptime }

        // Whether the sampling thread got its time constraint.
        var isTimeConstrained: Bool { constrained.load(ordering: .relaxed) }

        @MainActor
        init() {
            let main = mach_thread_self()
            let thread = Thread { [self] in
                constrained.store(Self.constrainThisThread(), ordering: .relaxed)
                var last = Self.sample(of: main)
                var sent = -1
                var starved: UInt64 = 0
                while running.load(ordering: .relaxed) {
                    var sample = Self.sample(of: main)
                    // Coalesced timers wake a polling main thread with the probe: 200 µs later it waits again.
                    if !sample.isWaiting {
                        usleep(200)
                        let again = Self.sample(of: main)
                        if again.isWaiting {
                            sample = again
                        }
                    }
                    // A ping waiting since `last` keeps the main thread from its run loop's idle wait.
                    if sent >= 0, answered.load(ordering: .relaxed) < sent {
                        let gap = UInt64(max(0, (sample.at - last.at) - (sample.cpu - last.cpu)) * 1e9)
                        let ran = sample.cpu > last.cpu
                        // A wait at one sample it ran past without answering, as a poll's, counts as a wait at both.
                        if last.isWaiting && (sample.isWaiting || ran) || sample.isWaiting && ran {
                            blocked.add(gap, ordering: .relaxed)
                            if last.state == TH_STATE_UNINTERRUPTIBLE || sample.state == TH_STATE_UNINTERRUPTIBLE {
                                uninterruptible.add(gap, ordering: .relaxed)
                            }
                        } else if !last.isWaiting, !sample.isWaiting {
                            starved += gap
                        }
                    }
                    let sampledAfter = sample.at - last.at
                    last = sample
                    sent += 1
                    let index = sent
                    let asked = Mark(
                        sample: sample, blocked: blocked.load(ordering: .relaxed),
                        uninterruptible: uninterruptible.load(ordering: .relaxed))
                    let starvedBefore = Double(starved) / 1e9
                    DispatchQueue.main.async {
                        let answer = Mark(
                            sample: Self.sample(of: main), blocked: self.blocked.load(ordering: .relaxed),
                            uninterruptible: self.uninterruptible.load(ordering: .relaxed))
                        self.answered.store(index, ordering: .relaxed)
                        let from = self.lastAnswer.withLock { previous in
                            defer { previous = answer }
                            return previous.map { $0.sample.at > asked.sample.at ? $0 : asked } ?? asked
                        }
                        let ping = Ping(
                            asked: asked.sample.at, waitedFrom: from.sample.at, answered: answer.sample.at,
                            busy: answer.sample.cpu - from.sample.cpu,
                            blocked: Double(answer.blocked - from.blocked) / 1e9,
                            uninterruptible: Double(answer.uninterruptible - from.uninterruptible) / 1e9,
                            starvedBefore: starvedBefore, sampledAfter: sampledAfter)
                        self.pings.withLock { $0.append(ping) }
                    }
                    usleep(5000)
                }
            }
            thread.qualityOfService = .userInteractive
            thread.start()
        }

        func stop() {
            running.store(false, ordering: .relaxed)
        }

        // Late and own are infinite when no ping was answered.
        func held(from start: Double, to end: Double) -> Held {
            pings.withLock { pings in
                let within = pings.filter { $0.answered >= start && $0.asked <= end }
                return Held(
                    late: within.map { $0.answered - $0.waitedFrom }.max() ?? .infinity,
                    busy: within.map(\.busy).max() ?? 0, blocked: within.map(\.blocked).max() ?? 0,
                    uninterruptible: within.map(\.uninterruptible).max() ?? 0,
                    own: within.map { $0.busy + $0.blocked }.max() ?? .infinity, pings: within.count,
                    sampledEvery: within.map(\.sampledAfter).max() ?? .infinity)
            }
        }

        // How long the main thread waited for a core between two times, once both are drained.
        func starved(from start: Double, to end: Double) -> Double {
            pings.withLock { pings in
                func before(_ time: Double) -> Double { pings.last { $0.asked <= time }?.starvedBefore ?? 0 }
                return before(end) - before(start)
            }
        }

        // Until a ping asked after `end` is answered: the main queue answers in order, so every ping before it was.
        func drain(after end: Double) async throws {
            let deadline = Self.now + 30
            while pings.withLock({ $0.last.map { $0.asked <= end } ?? true }), Self.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
        }

        // A 5 ms period with up to 1 ms of work, as an audio thread asks for, ahead of every timeshare thread: on a
        // 3-core runner a userInteractive sampling thread took 7 samples in 300 ms.
        private static func constrainThisThread() -> Bool {
            var timebase = mach_timebase_info_data_t()
            guard mach_timebase_info(&timebase) == KERN_SUCCESS else { return false }
            func ticks(_ nanoseconds: UInt64) -> UInt32 {
                UInt32(nanoseconds * UInt64(timebase.denom) / UInt64(timebase.numer))
            }
            var policy = thread_time_constraint_policy_data_t(
                period: ticks(5_000_000), computation: ticks(500_000), constraint: ticks(1_000_000), preemptible: 1)
            let count = mach_msg_type_number_t(
                MemoryLayout<thread_time_constraint_policy_data_t>.size / MemoryLayout<integer_t>.size)
            let result = withUnsafeMutablePointer(to: &policy) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    thread_policy_set(
                        pthread_mach_thread_np(pthread_self()), thread_policy_flavor_t(THREAD_TIME_CONSTRAINT_POLICY),
                        $0, count)
                }
            }
            return result == KERN_SUCCESS
        }

        private static func sample(of thread: thread_act_t) -> Sample {
            let at = now
            var info = thread_basic_info()
            var count = mach_msg_type_number_t(MemoryLayout<thread_basic_info>.size / MemoryLayout<integer_t>.size)
            let result = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    thread_info(thread, thread_flavor_t(THREAD_BASIC_INFO), $0, &count)
                }
            }
            guard result == KERN_SUCCESS else { return Sample(at: at, cpu: 0, state: TH_STATE_RUNNING) }
            let user = Double(info.user_time.seconds) + Double(info.user_time.microseconds) / 1_000_000
            return Sample(
                at: at,
                cpu: user + Double(info.system_time.seconds) + Double(info.system_time.microseconds) / 1_000_000,
                state: info.run_state)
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
        "main thread held at most \(ms(held.own)) (busy \(ms(held.busy)), blocked \(ms(held.blocked)), "
            + "uninterruptible \(ms(held.uninterruptible))), late at most \(ms(held.late)), \(held.pings) pings, "
            + "sampled every \(ms(held.sampledEvery)) at most, " + load
    }

    // ADR-0107 point 7 bounds the main thread's own time; how late it answers also counts cores other processes had.
    static func expectNotHeld(
        _ name: String, _ held: MainThreadProbe.Held, sourceLocation: SourceLocation = #_sourceLocation
    ) {
        #expect(held.pings > 0, "\(name): the main thread answered no ping", sourceLocation: sourceLocation)
        #expect(
            held.own < stall, "\(name) held the main thread \(ms(held.own)), \(words(held))",
            sourceLocation: sourceLocation)
    }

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
        // As an app's main thread runs; a command line process's runs at default, which builds share.
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0)
        let clock = clock
        trail = AuditTrail(
            store: store, heads: heads,
            identity: AuditTrail.Identity(build: "b", version: "1", processIdentifier: 1, account: "me"),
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
        let change: (after: Int, ListingTable.Change)? =
            switch listing.change {
            case .rows: nil
            case .contents(let indexes): (listing.after, .contents(indexes))
            case .added(let above, let below, let changed):
                (listing.after, .added(above: above, below: below, changed: changed))
            }
        return ListingTable.Rows(
            generation: listing.generation, count: rows.count, change: change, id: { rows[$0].id },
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
        // Once every ping asked until `end` was answered: at least one, none held 250 ms.
        func measure(_ name: String, from start: Double, to end: Double) async throws -> MainThreadProbe.Held {
            try await probe.drain(after: end)
            let held = probe.held(from: start, to: end)
            Self.expectNotHeld(name, held)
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
            let starved = shownAt.map { probe.starved(from: start, to: $0) } ?? 0
            report.append(
                "\(name): \(model.rows.count) rows shown after \(Self.ms(shown)), \(Self.ms(starved)) of it waiting "
                    + "for a core, " + Self.words(held))
            #expect(
                shown - starved < Self.shown,
                "\(name) showed after \(Self.ms(shown)), \(Self.ms(starved)) of it the main thread waiting for a core")
            return start
        }

        // Activity opens on its rows before a search, so the clear reuses their cells. The open test bounds an
        // opening's first screen; here it is only reported (ADR-0107 point 7).
        try await Task.sleep(for: .milliseconds(20))
        let opening = MainThreadProbe.now
        update()
        let opened = MainThreadProbe.now
        try await probe.drain(after: opened)
        report.append(
            "the first screen of \(model.rows.count) rows, which an opening holds: "
                + Self.words(probe.held(from: opening, to: opened)))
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
        let wrote = Mutex<Double?>(nil)
        let writing = Task {
            defer { wrote.withLock { $0 = MainThreadProbe.now } }
            for index in 0..<150 {
                try await call(10_000 + index, "tail-\(index)")
                written.withLock { $0.append(MainThreadProbe.now) }
                try await Task.sleep(for: .milliseconds(200))
            }
        }
        let tailStart = MainThreadProbe.now
        var shownAt: [Double] = []
        // Until every call shows, or a second after the writer ended, however long its writes took.
        while shownAt.count < 150, wrote.withLock({ $0.map { MainThreadProbe.now < $0 + Self.shown } ?? true }) {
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
        let next = shownAt.count
        let tailHeld = try await measure("the tail", from: tailStart, to: tailEnd)
        let delays = zip(shownAt, written.withLock { $0 }).map { shown, wrote in
            (all: shown - wrote, starved: probe.starved(from: wrote, to: shown))
        }
        let slowest = delays.max { $0.all - $0.starved < $1.all - $1.starved } ?? (0, 0)
        report.append(
            "the tail, 5 calls a second for 30 s: \(next) of 150 shown, the slowest after "
                + "\(Self.ms(delays.map(\.all).max() ?? 0)), less the main thread's waits for a core "
                + "\(Self.ms(slowest.all - slowest.starved)), " + Self.words(tailHeld))
        #expect(next == 150, "\(next) of 150 tail calls shown")
        #expect(
            slowest.all - slowest.starved < Self.shown,
            "a tail call showed after \(Self.ms(slowest.all)), \(Self.ms(slowest.starved)) of it waiting for a core")
        tail.cancel()

        try await step(
            "a column sort", { table.tableView.sortDescriptors = [NSSortDescriptor(key: "action", ascending: true)] },
            until: { model.sort == ActivitySort(.action, ascending: true) })
        try await step("newest first again", { model.sort = .newestFirst }, until: { true })
        try await step(
            "another machine's records", { model.show(AuditMachine(id: ids[1], name: Self.names[1])) },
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
    // main thread's bound. The Machine picker lists the library's machines alone, also once Range All with a search
    // that keeps nothing loads every clone's rows and a search goes a key at a time; a clone Other Machine… chose shows
    // in it while chosen.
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

        // Activity opens from the library window, which has drawn its sidebar's symbols and holds the window's search
        // field, the first text field a person focuses. What a process's first of each costs is paid there: AppKit
        // loads its text input and the search field's images. So is the process's first empty state, whose symbol's
        // font fontd resolves through a synchronous call that a loaded hosted runner answers late: the library shows
        // one while no machine is chosen, and Activity's inspector, shown by default, at its first opening (ADR-0107
        // point 7).
        try await Task.sleep(for: .milliseconds(20))
        let opening = MainThreadProbe.now
        let libraryWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.borderless], backing: .buffered,
            defer: false)
        libraryWindow.isReleasedWhenClosed = false
        let search = NSSearchField()
        libraryWindow.contentView = NSStackView(views: [
            NSHostingView(
                rootView: Label(
                    LibraryWords.title(of: .activity) ?? "", systemImage: LibraryWords.symbolName(of: .activity))),
            search,
            NSHostingView(
                rootView: ContentUnavailableView(LibraryWords.noMachineSelected, systemImage: "sidebar.left")),
        ])
        libraryWindow.makeFirstResponder(search)
        libraryWindow.layoutIfNeeded()
        libraryWindow.displayIfNeeded()
        libraryWindow.close()
        let drawn = MainThreadProbe.now
        try await probe.drain(after: drawn)
        let firsts = probe.held(from: opening, to: drawn)
        report.append(
            "the library window's sidebar symbol, empty state and search field, the process's first: busy "
                + "\(Self.ms(firsts.busy)), "
                + "blocked \(Self.ms(firsts.blocked)), uninterruptible \(Self.ms(firsts.uninterruptible)), late "
                + "\(Self.ms(firsts.late)), \(Self.load)")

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
            Self.expectNotHeld(name, held)
            #expect(shownAt != nil, "\(name) never showed")
        }

        // Each opening's own load shows once its first page made a listing, which holds 500 of the hour's calls, more
        // than a table's first screen asks for.
        var asked = model.newestListing
        let opened = { model.newestListing > asked && !model.isLoading && model.rows.count >= 500 }
        try await step("open", { stage.opened += 1 }, until: opened)
        #expect(model.machines.choices.count == 4, "\(model.machines.choices.count) choices")
        #expect(clones.allSatisfy { !model.machines.lists($0) })
        // In the app a person leaves Activity for another section before opening it again, each its own step.
        try await step("leave", { stage.isShown = false }, until: { true })
        asked = model.newestListing
        try await step(
            "open again",
            {
                stage.isShown = true
                stage.opened += 1
            }, until: opened)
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

        // Every page back to the trail's start, each naming more clones, which the picker doesn't list.
        try await step(
            "Range All, a search that keeps nothing",
            {
                model.navigate(to: nil)
                model.filter.search = "no-such-word"
                model.filter.range = .all
            }, until: { model.records >= 9_000 && !model.isLoading && !model.hasMore && model.rows.isEmpty })
        #expect(model.machines.choices.count == 4, "\(model.machines.choices.count) choices")
        for (index, text) in ["r", "ru", "run", "run-", "run-7"].enumerated() {
            try await step("Range All, search key \(index + 1)", { model.filter.search = text }, until: { true })
        }
        #expect(model.machines.choices.count == 4, "\(model.machines.choices.count) choices")
        try await step(
            "a clone Other Machine… chose",
            {
                model.filter.search = ""
                model.show(machine: clones[700], names: ["run-700-clone"])
            }, until: { !model.rows.isEmpty && model.rows.allSatisfy { $0.machine?.id == clones[700] } })
        #expect(model.machineChoice.id == clones[700] && !model.machines.lists(clones[700]))
        write(report, as: "open")
    }

    // auditMachines over a trail of over a hundred files answers from the writer's index and reads no file.
    @Test func auditMachinesOverManyFilesAnswersFromTheIndex() async throws {
        let clock = clock
        let small = AuditTrail(
            store: store, heads: heads,
            identity: AuditTrail.Identity(build: "b", version: "1", processIdentifier: 1, account: "me"),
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
        Self.expectNotHeld("paging", held)
        write(
            [
                "paging to the cap, a filter that keeps nothing: \(model.loadedRows) rows, \(model.listingRowsRead) "
                    + "read, after \(Self.ms(end - start)), " + Self.words(held)
            ], as: "paging")
    }

    // The probe reads a main thread held 300 ms as held whatever holds it, and an idle one as not held.
    @Test func theProbeReadsEachWayTheMainThreadIsHeld() async throws {
        let probe = MainThreadProbe()
        defer { probe.stop() }
        let lock = NSLock()
        let ways: [(String, () -> Void)] = [
            (
                "computing",
                {
                    let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                    while clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) < start + 300_000_000 {}
                }
            ),
            ("one sleep", { usleep(300_000) }),
            (
                "a lock another thread holds",
                {
                    let holding = DispatchSemaphore(value: 0)
                    Thread {
                        lock.lock()
                        holding.signal()
                        usleep(300_000)
                        lock.unlock()
                    }
                    .start()
                    holding.wait()
                    lock.lock()
                    lock.unlock()
                }
            ),
            (
                "a 1 ms polling sleep",
                {
                    let end = MainThreadProbe.now + 0.3
                    while MainThreadProbe.now < end {
                        usleep(1_000)
                    }
                }
            ),
        ]
        var report: [String] = []
        func read(_ name: String, from start: Double, to end: Double) async throws -> MainThreadProbe.Held {
            try await probe.drain(after: end)
            let held = probe.held(from: start, to: end)
            report.append(
                "\(name): read as \(Self.ms(held.own)) (busy \(Self.ms(held.busy)), blocked \(Self.ms(held.blocked)), "
                    + "uninterruptible \(Self.ms(held.uninterruptible))), late at most \(Self.ms(held.late)), "
                    + "\(held.pings) pings, sampled every \(Self.ms(held.sampledEvery)) at most, \(Self.load)")
            return held
        }
        for (name, hold) in ways {
            try await Task.sleep(for: .milliseconds(50))
            let start = MainThreadProbe.now
            hold()
            let held = try await read(name, from: start, to: MainThreadProbe.now)
            #expect(held.own >= 0.25, "\(name) read as \(Self.ms(held.own)), \(Self.words(held))")
        }
        #expect(probe.isTimeConstrained, "the sampling thread runs without its time constraint")
        let start = MainThreadProbe.now
        try await Task.sleep(for: .milliseconds(300))
        let idle = try await read("idle", from: start, to: MainThreadProbe.now)
        #expect(idle.own < Self.stall, "idle read as \(Self.ms(idle.own)), \(Self.words(idle))")
        write(report, as: "probe")
    }
}

// What the open test shows: Activity once opened, none while the person is elsewhere, Activity again for each opening,
// and the Other Machine… sheet's view over it.
@MainActor
@Observable
private final class ActivityStage {
    var opened = 0
    var isShown = true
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
            if stage.opened > 0, stage.isShown {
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
