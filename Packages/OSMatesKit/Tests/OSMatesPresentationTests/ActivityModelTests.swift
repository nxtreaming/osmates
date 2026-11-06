import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Observation
import Synchronization
import Testing

// Activity over the trail's reader and a trail in memory: rows joined, filtered and paged in the app, the tail after the
// trail's end (ADR-0107 points 7 and 9).
@MainActor
@Suite(.timeLimit(.minutes(1))) struct ActivityModelTests {
    final class Clock: Sendable {
        private let current = Mutex(Date(timeIntervalSince1970: 2_000_000_000))

        var now: Date { current.withLock { $0 } }

        func advance(minutes: Double) {
            current.withLock { $0 = $0.addingTimeInterval(minutes * 60) }
        }
    }

    // The reader, with the queries Activity sent; the next `failures` pages fail, as while osmatesd restarts.
    final class Spy: AuditService, Sendable {
        let reader: AuditReader
        let queries = Mutex<[AuditQuery]>([])
        let machinesAsked = Mutex(0)
        let failures = Mutex(0)

        init(_ reader: AuditReader) {
            self.reader = reader
        }

        func auditRecords(_ query: AuditQuery) async throws -> AuditPage {
            queries.withLock { $0.append(query) }
            let fails = failures.withLock { failures in
                defer { failures = max(failures - 1, 0) }
                return failures > 0
            }
            if fails {
                throw ServiceError.storageFailed("osmatesd is restarting.")
            }
            return try await reader.auditRecords(query)
        }

        func auditMachines() async throws -> [AuditedMachine] {
            machinesAsked.withLock { $0 += 1 }
            return try await reader.auditMachines()
        }

        func verifyAudit() async throws -> AuditVerification {
            try await reader.verifyAudit()
        }
    }

    static let agent = AuditActor(
        kind: .agent, session: "500@1999999990", client: "claude-code", clientKind: "team",
        organization: "Anthropic PBC")
    static let person = AuditActor(kind: .app)

    let store = FakeAuditStore()
    let heads = FakeAuditHeads()
    let clock = Clock()
    let trail: AuditTrail
    let spy: Spy
    let library: MachineLibrary
    let supervisor: VirtualMachineSupervisor
    let recordingStore = FakeRecordingStore()

    init() {
        let clock = clock
        trail = AuditTrail(
            store: store, heads: heads,
            identity: AuditTrail.Identity(build: "b", version: "1", processIdentifier: 1, account: "dat"),
            now: { clock.now })
        let trail = trail
        spy = Spy(
            AuditReader(
                store: store, heads: heads, snapshot: { await trail.snapshot() }, now: { clock.now },
                poll: .milliseconds(10)))
        library = .fake(store: FakeMachineStore())
        supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(), library: library,
            hostNetwork: FakeHostNetwork(), processes: FakeProcessMonitor(), processIdentifier: 1, version: "1",
            timing: VirtualMachineSupervisor.Timing(rejoinGrace: .milliseconds(10)))
    }

    func model(paging: ActivityModel.Paging = ActivityModel.Paging(), range: ActivityFilter.Range = .all) async
        -> ActivityModel
    {
        let clock = clock
        let model = ActivityModel(
            audit: spy, machines: supervisor, recordings: RecordingReader(store: recordingStore),
            timing: ActivityModel.Timing(tail: .milliseconds(200), retry: .milliseconds(20)), paging: paging,
            now: { clock.now })
        model.filter.range = range
        await model.load()
        return model
    }

    @discardableResult
    func call(
        _ tool: String, _ id: String, op: String, machine: AuditMachine? = AuditMachine(name: "dev"),
        by actor: AuditActor = agent, outcome: AuditOutcome = .ok
    ) async throws -> AuditTicket? {
        let ticket = try await trail.begin(
            AuditCall(op: op, machine: machine), by: actor, tool: AuditToolCall(name: tool, call: id))
        await trail.end(ticket, outcome, detail: [:])
        return ticket
    }

    func row(_ model: ActivityModel, tool: String) -> ActivityRow? {
        model.rows.first { $0.tool?.name == tool }
    }

    @Test func joinsACallWithItsResultAndJobEnd() async throws {
        await trail.open()
        let ticket = try await trail.begin(
            AuditCall(op: "exec", machine: AuditMachine(name: "dev"), startsJob: true), by: Self.agent,
            tool: AuditToolCall(name: "vm_exec", call: "7"))
        await trail.end(ticket, .ok, detail: [:])
        let status = JobStatus(
            id: JobID(), kind: .execute, summary: "", machine: "dev", state: .failed,
            result: .process(GuestProcessState(isRunning: false, exitCode: 2)))
        await trail.jobEnded(status, ticket: ticket)
        let model = await model()
        let exec = try #require(row(model, tool: "vm_exec"))
        #expect(exec.lines.count == 3 && exec.kind == .call)
        #expect(exec.records.map(\.record.type) == [.call, .result, .job])
        #expect(model.rows.filter { $0.kind == .result || $0.kind == .job }.isEmpty)
    }

    // Read back in time, a result's page comes before its call's.
    @Test func joinsAResultThatCameAPageBeforeItsCall() async throws {
        await trail.open()
        try await call("screen_capture", "1", op: "screenshot", outcome: AuditOutcome(.failed, error: "noDisplay"))
        let model = await model(paging: ActivityModel.Paging(pageSize: 1, wanted: 1000))
        let capture = try #require(row(model, tool: "screen_capture"))
        #expect(capture.outcome == .failed && capture.lines.count == 2)
    }

    // A call before the range whose result falls in it: the result is a row of its own once the range is read.
    @Test func aResultWithoutItsCallBecomesARowWhenLoadingEnds() async throws {
        await trail.open()
        try await call("vm_info", "1", op: "info")
        await trail.close()
        clock.advance(minutes: 120)
        let file = try #require(store.names.first)
        var lines = AuditLine.lines(of: store.files[file]?.data ?? Data()).lines
        let last = try #require(lines.indices.last)
        var result = try AuditLine.parse(lines[last]).get().record
        try #require(result.type == .result)
        result.time = AuditRecord.time(clock.now.addingTimeInterval(-600))
        lines[last] = try AuditLine.encode(result).line.dropLast()
        store.setData(lines.reduce(Data()) { $0 + $1 + Data([0x0A]) }, of: file)
        let model = await model(range: .lastHour)
        #expect(model.rows.map(\.kind) == [.result])
        #expect(model.rows.first?.outcome == .ok)
    }

    @Test func showsEventsSessionsGapsAndPrunes() async throws {
        await trail.open()
        try await call("vm_info", "0", op: "info")
        clock.advance(minutes: 91 * 24 * 60)
        await trail.session(Self.agent, opened: true, detail: [:])
        await trail.recording(
            .opened(RecordingID(), machine: AuditMachine(name: "dev"), session: "500@1999999990", setting: .on))
        store.fail("The volume is full.")
        _ = try? await trail.begin(AuditCall(op: "deleteMachine"), by: Self.person, tool: nil)
        store.fail(nil)
        try await call("vm_info", "1", op: "info")
        let model = await model()
        let kinds = Set(model.rows.map(\.kind))
        #expect(kinds.isSuperset(of: [.session, .event, .gap, .prune, .file, .call]), "\(kinds)")
        #expect(model.rows.first { $0.kind == .gap }?.isProblem == true)
    }

    @Test func aLineThatIsNoRecordNamesItsFileAndLine() async throws {
        await trail.open()
        try await call("vm_info", "1", op: "info")
        try await call("vm_info", "2", op: "info")
        await trail.close()
        let file = try #require(store.names.first)
        var lines = AuditLine.lines(of: store.files[file]?.data ?? Data()).lines
        lines.insert(Data("not a record".utf8), at: 2)
        store.setData(lines.reduce(Data()) { $0 + $1 + Data([0x0A]) }, of: file)
        let model = await model()
        let line = try #require(model.rows.first { $0.kind == .unreadable })
        #expect(line.file == file && line.line == 3)
        #expect(line.outcome == .unreadable && line.isProblem)
    }

    @Test func marksAChangedLine() async throws {
        await trail.open()
        try await call("vm_info", "1", op: "info")
        await trail.close()
        let file = try #require(store.names.first)
        let text = String(decoding: store.files[file]?.data ?? Data(), as: UTF8.self)
        store.setData(Data(text.replacing("\"vm_info\"", with: "\"vm_list\"").utf8), of: file)
        let model = await model()
        let changed = try #require(row(model, tool: "vm_list"))
        #expect(changed.outcome == .changed && !changed.intact && changed.isProblem)
        model.filter.problemsOnly = true
        await model.waitForRows()
        #expect(model.rows.contains { $0.id == changed.id })
    }

    @Test func filtersByMachineIdentifierOrAnyOfItsNames() async throws {
        await trail.open()
        let id = VirtualMachineID()
        try await call("vm_info", "1", op: "info", machine: AuditMachine(id: id, name: "dev"))
        try await call("vm_info", "2", op: "info", machine: AuditMachine(name: "renamed"))
        try await call("vm_info", "3", op: "info", machine: AuditMachine(id: id, name: "renamed"))
        try await call("vm_info", "4", op: "info", machine: AuditMachine(name: "other"))
        let model = await model()
        model.show(machine: id, names: ["dev", "renamed"])
        await model.waitForRows()
        #expect(Set(model.rows.compactMap(\.tool?.call)) == ["1", "2", "3"])
        model.filter.machine = nil
        await model.waitForRows()
        #expect(model.rows.compactMap(\.tool?.call).count == 4)
    }

    @Test func listsGoneMachinesFromLoadedRows() async throws {
        await trail.open()
        _ = try await supervisor.createMachine(
            MachineRequest(name: "kept", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        let gone = VirtualMachineID()
        try await call("vm_info", "1", op: "info", machine: AuditMachine(id: gone, name: "gone"))
        let model = await model()
        #expect(model.library.map(\.name) == ["kept"])
        #expect(model.goneMachines == [ActivityFilter.Machine(id: gone, names: ["gone"])])
    }

    @Test func otherMachineReadsAuditMachinesOnlyWhenAsked() async throws {
        await trail.open()
        try await call("vm_info", "1", op: "info")
        let model = await model()
        #expect(spy.machinesAsked.withLock { $0 } == 0)
        _ = try await model.otherMachines()
        #expect(spy.machinesAsked.withLock { $0 } == 1)
    }

    @Test func filtersByFrom() async throws {
        await trail.open()
        try await call("vm_info", "1", op: "info")
        try await call("vm_info", "2", op: "info", by: Self.person)
        try await call("vm_info", "3", op: "info", by: AuditActor(kind: .cli, session: "600@1", client: "codex"))
        let model = await model()
        model.filter.from = .agents
        await model.waitForRows()
        #expect(Set(model.rows.compactMap(\.tool?.call)) == ["1", "3"])
        model.filter.from = .you
        await model.waitForRows()
        #expect(model.rows.compactMap(\.tool?.call) == ["2"])
        model.filter.from = .client("codex")
        await model.waitForRows()
        #expect(model.rows.compactMap(\.tool?.call) == ["3"])
        model.filter.from = .osmates
        await model.waitForRows()
        #expect(model.rows.allSatisfy { $0.actor?.kind == .osmatesd })
        #expect(model.clients == ["codex", "claude-code"])
    }

    @Test func problemsOnly() async throws {
        await trail.open()
        try await call("vm_info", "1", op: "info")
        try await call(
            "input_actions", "2", op: "perform", outcome: AuditOutcome(.asked, operation: "typing into dev"))
        try await call("vm_exec", "3", op: "exec", outcome: AuditOutcome(.refused, reason: "profile"))
        let model = await model()
        model.filter.problemsOnly = true
        await model.waitForRows()
        #expect(Set(model.rows.compactMap(\.tool?.call)) == ["2", "3"])
        #expect(model.rows.compactMap(\.outcome).contains(.asked))
    }

    @Test func searchesTheRowsWords() async throws {
        await trail.open()
        try await call("vm_info", "1", op: "info")
        try await call("screen_capture", "2", op: "screenshot", machine: AuditMachine(name: "build-server"))
        let model = await model()
        model.filter.search = "BUILD screen"
        await model.waitForRows()
        #expect(model.rows.compactMap(\.tool?.call) == ["2"])
        model.filter.search = "nothing-like-this"
        await model.waitForRows()
        #expect(model.rows.isEmpty)
    }

    func calls(_ count: Int) async throws {
        await trail.open()
        for index in 0..<count {
            try await call("vm_info", "\(index)", op: "info")
        }
    }

    @Test func loadsTheFirstPageOnly() async throws {
        try await calls(30)
        let model = await model(paging: ActivityModel.Paging(pageSize: 10, nearEnd: 2, wanted: 4))
        #expect(spy.queries.withLock { $0.count } == 1 && model.hasMore)
        #expect(model.records == 10)
    }

    @Test func loadsMoreNearTheEnd() async throws {
        try await calls(30)
        let model = await model(paging: ActivityModel.Paging(pageSize: 10, nearEnd: 2, wanted: 4))
        try #require(!model.rows.isEmpty)
        await model.rowShown(at: 0)
        #expect(spy.queries.withLock { $0.count } == 1)
        await model.rowShown(at: model.rows.count - 1)
        #expect(spy.queries.withLock { $0.count } == 2)
        #expect(spy.queries.withLock { $0.last?.before } != nil)
    }

    @Test func loadsMoreWhileFewerThan200RowsMatch() async throws {
        try await calls(30)
        let model = await model(paging: ActivityModel.Paging(pageSize: 10))
        #expect(!model.hasMore && model.records == store.records.count)
        #expect(spy.queries.withLock { $0.count } > 1)
    }

    @Test func stopsAtTheRangeStart() async throws {
        try await calls(3)
        clock.advance(minutes: 120)
        try await call("vm_info", "late", op: "info")
        let model = await model(range: .lastHour)
        #expect(model.rows.compactMap(\.tool?.call) == ["late"])
        #expect(!model.hasMore && !model.isCapped)
        #expect(spy.queries.withLock { $0.first?.since } == clock.now.addingTimeInterval(-3600))
    }

    @Test func stopsAt100000RecordsWithItsNote() async throws {
        try await calls(30)
        let model = await model(paging: ActivityModel.Paging(pageSize: 10, maximumRecords: 20))
        #expect(model.isCapped && !model.hasMore && model.records == 20)
    }

    @Test func tailWaitsAfterTheEnd() async throws {
        try await calls(2)
        let model = await model()
        let tail = Task { await model.tail() }
        try await waitUntil { spy.queries.withLock { $0.contains { $0.wait > .zero } } }
        try await call("input_actions", "live", op: "perform")
        try await waitUntil { model.rows.first?.tool?.call == "live" && model.rows.first?.outcome == .ok }
        tail.cancel()
        let waiting = try #require(spy.queries.withLock { $0.first { $0.wait > .zero } })
        #expect(waiting.after != nil && waiting.newestFirst == false && waiting.wait == .milliseconds(200))
    }

    // The tail's page fails, and so does the first reload; the next reload brings the tail back.
    @Test func aFailedReloadIsTriedAgain() async throws {
        try await calls(2)
        let model = await model()
        spy.failures.withLock { $0 = 2 }
        let tail = Task { await model.tail() }
        try await waitUntil { model.problem == nil && spy.failures.withLock { $0 } == 0 }
        try await call("input_actions", "after", op: "perform")
        try await waitUntil { model.rows.first?.tool?.call == "after" }
        tail.cancel()
        #expect(model.isLoaded)
    }

    // The tail's rows count apart from the range's, and as many as a range may load bring a reload.
    @Test func aLongTailLoadsTheRangeAgain() async throws {
        try await calls(2)
        let model = await model(paging: ActivityModel.Paging(pageSize: 10, maximumRecords: 8))
        let read = model.records
        let tail = Task { await model.tail() }
        try await waitUntil { spy.queries.withLock { $0.contains { $0.wait > .zero } } }
        try await call("vm_info", "tail-1", op: "info")
        try await waitUntil { model.rows.first?.tool?.call == "tail-1" }
        #expect(model.records == read && !model.isCapped)
        for index in 2...8 {
            try await call("vm_info", "tail-\(index)", op: "info")
        }
        try await waitUntil { spy.queries.withLock { $0.filter(\.newestFirst).count } >= 2 }
        try await waitUntil { model.rows.first?.tool?.call == "tail-8" && !model.isLoading }
        tail.cancel()
        #expect(model.isCapped && model.rows.filter { $0.tool?.call == "tail-8" }.count == 1)
    }

    // A link may ask for a machine before the library is read: its name joins once it is.
    @Test func aMachineAskedForBeforeTheLibraryTakesItsName() async throws {
        await trail.open()
        let made = try await supervisor.createMachine(
            MachineRequest(name: "kept", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        try await call("vm_info", "1", op: "info", machine: AuditMachine(name: "kept"))
        try await call("vm_info", "2", op: "info", machine: AuditMachine(name: "other"))
        let clock = clock
        let model = ActivityModel(
            audit: spy, machines: supervisor, recordings: RecordingReader(store: recordingStore),
            timing: ActivityModel.Timing(tail: .milliseconds(200), retry: .milliseconds(20)), now: { clock.now })
        model.filter.range = .all
        model.show(machine: made.id)
        #expect(model.filter.machine == ActivityFilter.Machine(id: made.id, names: []))
        await model.load()
        #expect(model.filter.machine?.names == ["kept"])
        #expect(model.rows.compactMap(\.tool?.call) == ["1"])
        model.show(machine: nil)
        #expect(model.filter.machine == nil)
    }

    @Test func anEmptyRangeStillTails() async throws {
        try await calls(1)
        clock.advance(minutes: 120)
        let model = await model(range: .lastHour)
        #expect(model.rows.isEmpty)
        let tail = Task { await model.tail() }
        try await waitUntil { spy.queries.withLock { $0.contains { $0.wait > .zero } } }
        try await call("vm_info", "new", op: "info")
        try await waitUntil { model.rows.contains { $0.tool?.call == "new" } }
        tail.cancel()
    }

    // Each listing the model shows, as the table sees them; counted as it changes, read once it did.
    final class Changes: Sendable {
        private let changes = Mutex(0)
        private let listings = Mutex<[ActivityListing]>([])

        var count: Int { changes.withLock { $0 } }
        var shown: [ActivityListing] { listings.withLock { $0 } }

        @MainActor
        func follow(_ model: ActivityModel) {
            withObservationTracking {
                _ = model.listing
            } onChange: {
                self.changes.withLock { $0 += 1 }
                Task { @MainActor in
                    self.listings.withLock { $0.append(model.listing) }
                    self.follow(model)
                }
            }
        }
    }

    // Each change shows a new listing that says whether the table reloads all rows or some.
    @Test func eachChangeShowsAListingThatSaysHowItDiffers() async throws {
        try await calls(30)
        let model = await model(paging: ActivityModel.Paging(pageSize: 10, nearEnd: 2, wanted: 4))
        let first = model.listing.generation
        await model.loadMore()
        #expect(model.listing.generation > first && model.rows.count > 5 && model.listing.change == .rows)
        let paged = model.listing.generation
        model.filter.problemsOnly = true
        model.filter.problemsOnly = true
        await model.waitForRows()
        #expect(model.listing.generation == paged + 1 && model.rows.isEmpty)
        model.filter.problemsOnly = false
        model.sort = ActivitySort(.machine, ascending: true)
        await model.waitForRows()
        #expect(model.listing.generation == model.newestListing && model.listing.change == .rows)
        model.sort = .newestFirst
        await model.waitForRows()
        let index = try #require(model.listing.index(of: model.rows[3].id))
        #expect(index == 3 && model.listing[model.rows[3].id] == model.rows[3])
    }

    // A call's result that joins it changes its row and no other: the table reloads only that row.
    @Test func aJoinedResultReloadsOnlyItsRow() async throws {
        try await calls(3)
        let model = await model()
        let tail = Task { await model.tail() }
        try await waitUntil { spy.queries.withLock { $0.contains { $0.wait > .zero } } }
        let ticket = try await trail.begin(
            AuditCall(op: "perform", machine: AuditMachine(name: "dev")), by: Self.agent,
            tool: AuditToolCall(name: "input_actions", call: "live"))
        try await waitUntil { model.rows.first?.tool?.call == "live" }
        #expect(model.rows.first?.outcome == .pending)
        let before = model.listing
        await trail.end(ticket, AuditOutcome(.refused, reason: "profile"), detail: [:])
        try await waitUntil { model.rows.first?.outcome == .refused }
        tail.cancel()
        #expect(model.listing.change == .contents(IndexSet(integer: 0)))
        #expect(model.listing.after == before.generation && model.rows.count == before.rows.count)
    }

    // A burst of calls changes the table once, `coalesce` after the change before it.
    @Test func theTailChangesTheTableOncePerInterval() async throws {
        try await calls(2)
        let clock = clock
        let model = ActivityModel(
            audit: spy, machines: supervisor, recordings: RecordingReader(store: recordingStore),
            timing: ActivityModel.Timing(tail: .milliseconds(200), retry: .milliseconds(20), coalesce: .seconds(3)),
            now: { clock.now })
        model.filter.range = .all
        await model.load()
        let changes = Changes()
        changes.follow(model)
        let tail = Task { await model.tail() }
        try await waitUntil { spy.queries.withLock { $0.contains { $0.wait > .zero } } }
        try await call("input_actions", "first", op: "perform")
        try await waitUntil { model.rows.first?.tool?.call == "first" && model.rows.first?.outcome == .ok }
        let before = changes.count
        for index in 1...5 {
            try await call("input_actions", "burst-\(index)", op: "perform")
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(model.rows.first?.tool?.call == "first", "the burst waits for the interval")
        try await waitUntil { model.rows.first?.tool?.call == "burst-5" }
        tail.cancel()
        #expect(changes.count - before == 1, "\(changes.count - before) changes")
        #expect(model.rows.prefix(5).compactMap(\.tool?.call) == (1...5).reversed().map { "burst-\($0)" })
    }

    // A page that loads while the tail waits out the interval stays when the tail's rows show.
    @Test func aPageLoadedWhileTheTailWaitsStays() async throws {
        try await calls(30)
        let clock = clock
        let model = ActivityModel(
            audit: spy, machines: supervisor, recordings: RecordingReader(store: recordingStore),
            timing: ActivityModel.Timing(tail: .milliseconds(200), retry: .milliseconds(20), coalesce: .seconds(2)),
            paging: ActivityModel.Paging(pageSize: 10, nearEnd: 2, wanted: 4), now: { clock.now })
        model.filter.range = .all
        await model.load()
        #expect(model.records == 10 && model.hasMore)
        let tail = Task { await model.tail() }
        try await waitUntil { spy.queries.withLock { $0.contains { $0.wait > .zero } } }
        try await call("input_actions", "first", op: "perform")
        try await waitUntil { model.rows.first?.tool?.call == "first" && model.rows.first?.outcome == .ok }
        try await call("input_actions", "second", op: "perform")
        try await Task.sleep(for: .milliseconds(300))
        await model.loadMore()
        #expect(model.records == 20 && model.rows.first?.tool?.call == "second")
        // The tail asked for what came while it waited, showed its rows, and waits again.
        try await waitUntil {
            spy.queries.withLock { queries in
                guard let drained = queries.lastIndex(where: { $0.after != nil && $0.wait == .zero }) else {
                    return false
                }
                return queries[(drained + 1)...].contains { $0.wait > .zero }
            }
        }
        tail.cancel()
        #expect(model.records == 20 && model.rows.first?.tool?.call == "second")
    }

    // Each keystroke of a search asks for a listing; only the newest shows, and never one asked for before it.
    @Test func onlyTheNewestListingShows() async throws {
        try await calls(2_000)
        let model = await model(paging: ActivityModel.Paging(wanted: 5_000))
        let changes = Changes()
        changes.follow(model)
        for text in ["1", "12", "123", "1234", "123"] {
            model.filter.search = text
        }
        await model.waitForRows()
        try await waitUntil { changes.shown.last?.generation == model.newestListing }
        #expect(
            Set(model.rows.compactMap(\.tool?.call)) == Set((0..<2_000).map(String.init).filter { $0.contains("123") }))
        let generations = changes.shown.map(\.generation)
        #expect(generations == generations.sorted() && Set(generations).count == generations.count)
    }

    // A column sorts either way; rows that tie keep the trail's order, newest first.
    @Test func sortsByEachColumnAndKeepsTheTrailsOrderForTies() async throws {
        await trail.open()
        try await call("vm_info", "1", op: "info", machine: AuditMachine(name: "b"))
        clock.advance(minutes: 1)
        try await call("screen_capture", "2", op: "screenshot", machine: AuditMachine(name: "a"))
        clock.advance(minutes: 1)
        try await call("vm_info", "3", op: "info", machine: AuditMachine(name: "a"))
        clock.advance(minutes: 1)
        try await call("vm_exec", "4", op: "exec", machine: AuditMachine(name: "b"), outcome: AuditOutcome(.refused))
        let model = await model()
        let calls = { model.rows.compactMap(\.tool?.call) }
        model.sort = ActivitySort(.machine, ascending: true)
        await model.waitForRows()
        #expect(calls() == ["3", "2", "4", "1"])
        model.sort = ActivitySort(.machine, ascending: false)
        await model.waitForRows()
        #expect(calls() == ["4", "1", "3", "2"])
        model.sort = ActivitySort(.action, ascending: true)
        await model.waitForRows()
        #expect(calls() == ["2", "4", "3", "1"])
        model.sort = ActivitySort(.outcome, ascending: false)
        await model.waitForRows()
        #expect(calls().first == "4")
        model.sort = ActivitySort(.time, ascending: true)
        await model.waitForRows()
        #expect(calls() == ["1", "2", "3", "4"])
    }

    // The trail's machines, the latest made first, so that one just made or deleted is among the first rows.
    @Test func otherMachinesComeNewestFirst() async throws {
        await trail.open()
        let recorded = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(), library: .fake(store: FakeMachineStore()),
            hostNetwork: FakeHostNetwork(), processes: FakeProcessMonitor(), processIdentifier: 1, version: "1",
            audit: trail)
        for name in ["older", "newer"] {
            _ = try await recorded.createMachine(
                MachineRequest(name: name, image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
            clock.advance(minutes: 1)
        }
        let model = await model()
        #expect(try await model.otherMachines().map(\.names) == [["newer"], ["older"]])
    }

    // 10,000 rows: each change returns at once and shows well within a second.
    @Test func filtersTenThousandRowsOffTheMainActor() async throws {
        await trail.open()
        let machines = [AuditMachine(name: "dev"), AuditMachine(name: "other")]
        for index in 0..<10_000 {
            try await call(
                "vm_info", "\(index)", op: "info", machine: machines[index % 2],
                outcome: index % 10 == 0 ? AuditOutcome(.refused) : .ok)
        }
        let model = await model(paging: ActivityModel.Paging(wanted: 20_000))
        #expect(model.rows.count > 10_000, "its calls and the file's first record")
        let changes: [(String, @MainActor () -> Void)] = [
            ("problems", { model.filter.problemsOnly = true }),
            ("all", { model.filter.problemsOnly = false }),
            ("machine", { model.show(machine: nil, names: ["other"]) }),
            ("search", { model.filter.search = "99" }),
            ("sort", { model.sort = ActivitySort(.action, ascending: true) }),
        ]
        for (name, change) in changes {
            let started = ContinuousClock.now
            change()
            let returned = ContinuousClock.now - started
            await model.waitForRows()
            let shown = ContinuousClock.now - started
            #expect(returned < .milliseconds(50), "\(name) held the main actor \(returned)")
            #expect(shown < .seconds(1), "\(name) showed after \(shown)")
        }
    }

    @Test func findsTheRecordingThatCoversARow() async throws {
        await trail.open()
        let machine = RecordedMachine(
            id: VirtualMachineID(), name: "dev", system: .linux, engine: .virtualization, setting: .on)
        let id = RecordingID()
        let opened = clock.now.addingTimeInterval(-60)
        let index =
            try RecordingIndexLine.open(at: opened, seq: 1, by: Self.agent, machine: machine).line
            + RecordingIndexLine.close(
                at: clock.now.addingTimeInterval(60), reason: .sessionEnded, calls: 1, files: 0, bytes: 0
            ).line
        recordingStore.seed(id, machine: machine.id, files: [RecordingFiles.index: index])
        try await call("vm_info", "1", op: "info", machine: AuditMachine(id: machine.id, name: "dev"))
        try await call("vm_info", "2", op: "info", machine: AuditMachine(id: VirtualMachineID(), name: "other"))
        let model = await model()
        let covered = try #require(model.rows.first { $0.tool?.call == "1" })
        #expect(await model.recording(for: covered)?.id == id)
        let other = try #require(model.rows.first { $0.tool?.call == "2" })
        #expect(await model.recording(for: other) == nil)
    }

    @Test func verifyShowsProblemsAndNotes() async throws {
        await trail.open()
        try await call("vm_info", "1", op: "info")
        heads.fail("log show exited 1: Must be admin to run 'stream' or 'show' command")
        await trail.close()
        let file = try #require(store.names.first)
        let text = String(decoding: store.files[file]?.data ?? Data(), as: UTF8.self)
        store.setData(Data(text.replacing("\"vm_info\"", with: "\"vm_list\"").utf8), of: file)
        let model = await model()
        await model.verify()
        guard case .done(let verification)? = model.verification else {
            Issue.record("no verification: \(String(describing: model.verification))")
            return
        }
        #expect(verification.problems.map(\.kind).contains(.changed))
        #expect(verification.notes.contains { $0.contains("Must be admin") })
    }

    func waitUntil(_ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record("the condition never held")
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
