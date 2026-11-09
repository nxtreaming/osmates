import Foundation
import OSMatesApplication
import OSMatesDomain
import Observation

// A call joined with its result and job end, or any other line of the trail (ADR-0107 point 7).
public struct ActivityRow: Identifiable, Hashable, Sendable {
    public enum Kind: Hashable, Sendable {
        case call, result, job, event, session, file, gap, prune, unreadable
    }

    public enum Outcome: Hashable, Sendable {
        case ok, refused, asked, failed, cancelled
        // The line's stored hash is not its own.
        case changed
        // Not a record of the trail.
        case unreadable
        // A call whose result has not come.
        case pending
    }

    // The file and line of its first line.
    public var id: String
    public var file: String
    public var line: Int
    public var seq: UInt64?
    public var time: Date?
    public var kind: Kind
    public var machine: AuditMachine?
    public var actor: AuditActor?
    public var tool: AuditToolCall?
    public var op: String?
    public var outcome: Outcome?
    public var intact: Bool
    // The trail's own lines: the call's, its result's and its job end's.
    public var lines: [String]
    // What the Action and From columns show, which search and sort read too.
    public var action = ""
    public var from = ""
    // What search reads: the shown words and the records' own.
    public var words: String

    public var isProblem: Bool {
        switch outcome {
        case .refused, .asked, .failed, .changed, .unreadable: true
        case .ok, .cancelled, .pending, nil: kind == .gap
        }
    }

    // A program of an agent: its session, or a command with a client above it.
    public var isAgent: Bool {
        actor?.kind == .agent || (actor?.kind == .cli && actor?.client != nil)
    }

    public var isPerson: Bool {
        guard let actor else { return false }
        return actor.kind == .app || actor.kind == .window || (actor.kind == .cli && actor.client == nil)
    }

    public var records: [AuditParsedLine] {
        lines.compactMap { try? AuditLine.parse(Data($0.utf8)).get() }
    }

    // The table's sort keys.
    public var sortTime: Date { time ?? .distantPast }
    public var sortMachine: String { machine?.name ?? machine?.id?.description ?? "" }
    public var sortOutcome: Int {
        switch outcome {
        case .ok: 0
        case .pending: 1
        case .cancelled: 2
        case .asked: 3
        case .refused: 4
        case .failed: 5
        case .unreadable: 6
        case .changed: 7
        case nil: -1
        }
    }

    init(file: String, line: Int, text: String, words shown: Words = .raw) {
        id = "\(file):\(line)"
        self.file = file
        self.line = line
        kind = .unreadable
        outcome = .unreadable
        intact = false
        lines = [text]
        words = ""
        show(shown)
        words += " \(file) \(line)"
    }

    init(file: String, line: Int, text: String, parsed: AuditParsedLine, words shown: Words = .raw) {
        let record = parsed.record
        id = "\(file):\(line)"
        self.file = file
        self.line = line
        seq = record.seq
        time = record.date
        kind =
            switch record.type {
            case .call: .call
            case .result: .result
            case .job: .job
            case .event: .event
            case .session: .session
            case .file: .file
            case .gap: .gap
            case .prune: .prune
            }
        machine = record.machine
        actor = record.by
        tool = record.tool
        op = record.op
        intact = parsed.intact
        lines = [text]
        words = ""
        outcome =
            if !parsed.intact {
                .changed
            } else if record.type == .call {
                .pending
            } else {
                record.outcome.map(Self.outcome)
            }
        show(shown)
        words += " " + Self.words(of: record)
    }

    private mutating func show(_ shown: Words) {
        action = shown.action(self)
        from = shown.from(actor)
        words = action + " " + from
    }

    static func outcome(_ outcome: AuditOutcome) -> Outcome {
        switch outcome.result {
        case .ok: .ok
        case .refused: .refused
        case .asked: .asked
        case .failed: .failed
        case .cancelled: .cancelled
        }
    }

    // A call takes its result's outcome, and its job end's when the program failed or was cancelled.
    mutating func join(_ text: String, _ parsed: AuditParsedLine) {
        lines.append(text)
        if !parsed.intact {
            intact = false
            outcome = .changed
        } else if outcome != .changed, let result = parsed.record.outcome {
            let joined = Self.outcome(result)
            if parsed.record.type == .result || joined != .ok {
                outcome = joined
            }
        }
        words += " " + Self.words(of: parsed.record)
    }

    static func words(of record: AuditRecord) -> String {
        var parts = [record.type.rawValue, record.op, record.tool?.name, record.tool?.call, record.machine?.name]
        parts.append(record.machine?.id?.description)
        parts += [record.by?.kind.rawValue, record.by?.client, record.by?.session, record.by?.organization]
        parts += [record.outcome?.result.rawValue, record.outcome?.error, record.outcome?.reason]
        parts += [record.outcome?.operation, record.outcome?.text, record.job?.description]
        parts += record.detail.values.map(\.flatText)
        return parts.compactMap(\.self).joined(separator: " ")
    }
}

extension ActivityRow {
    // The views' words for a row, from their String Catalog; without them, the trail's own names.
    public struct Words: Sendable {
        public var action: @Sendable (ActivityRow) -> String
        public var from: @Sendable (AuditActor?) -> String

        public init(
            action: @escaping @Sendable (ActivityRow) -> String, from: @escaping @Sendable (AuditActor?) -> String
        ) {
            self.action = action
            self.from = from
        }

        public static let raw = Words(
            action: { $0.tool?.name ?? $0.op ?? "" }, from: { $0?.client ?? $0?.kind.rawValue ?? "" })
    }
}

extension AuditValue {
    var flatText: String {
        switch self {
        case .string(let text): text
        case .integer(let number): String(number)
        case .bool(let flag): String(flag)
        case .array(let values): values.map(\.flatText).joined(separator: " ")
        case .object(let members): members.values.map(\.flatText).joined(separator: " ")
        }
    }
}

// The toolbar's range, machine, who, problems and search; every filter runs in the app over the pages osmatesd gives.
public struct ActivityFilter: Hashable, Sendable {
    public enum Range: String, CaseIterable, Hashable, Sendable {
        case lastHour, today, last7Days, last30Days, all

        public func start(now: Date, calendar: Calendar = .current) -> Date? {
            switch self {
            case .lastHour: now.addingTimeInterval(-60 * 60)
            case .today: calendar.startOfDay(for: now)
            case .last7Days: calendar.date(byAdding: .day, value: -7, to: now)
            case .last30Days: calendar.date(byAdding: .day, value: -30, to: now)
            case .all: nil
            }
        }
    }

    public enum From: Hashable, Sendable {
        case everyone
        // Agents' sessions and commands with a client above them.
        case agents
        // The app, a machine's window and commands the person typed.
        case you
        case osmates
        // One client, by the name records give it.
        case client(String)
    }

    // A machine by its identifier, and every name it had; a record with no identifier is taken by its name.
    public struct Machine: Hashable, Sendable {
        public var id: VirtualMachineID?
        public var names: Set<String>

        public init(id: VirtualMachineID?, names: Set<String>) {
            self.id = id
            self.names = names
        }

        func matches(_ machine: AuditMachine?) -> Bool {
            guard let machine else { return false }
            if let found = machine.id, let id { return found == id }
            return machine.name.map(names.contains) ?? false
        }
    }

    public var range: Range = .today
    public var machine: Machine?
    public var from: From = .everyone
    public var problemsOnly = false
    public var search = ""
    // Show This Session.
    public var session: String?

    public init() {}

    // Navigating here for a machine keeps the range and starts the rest afresh.
    public func navigated(to machine: Machine?) -> ActivityFilter {
        var filter = ActivityFilter()
        filter.range = range
        filter.machine = machine
        return filter
    }

    // The search split into its words once, not for each row.
    struct Matcher: Sendable {
        let filter: ActivityFilter
        let query: SearchQuery

        func matches(_ row: ActivityRow) -> Bool {
            if let machine = filter.machine, !machine.matches(row.machine) { return false }
            if let session = filter.session, row.actor?.session != session { return false }
            if filter.problemsOnly, !row.isProblem { return false }
            switch filter.from {
            case .everyone: break
            case .agents: guard row.isAgent else { return false }
            case .you: guard row.isPerson else { return false }
            case .osmates: guard row.actor?.kind == .osmatesd else { return false }
            case .client(let name): guard row.isAgent, row.actor?.client == name else { return false }
            }
            return query.matches([row.words])
        }
    }

    func matcher() -> Matcher {
        Matcher(filter: self, query: SearchQuery(search))
    }
}

// Pages, parsing and joins stay off the main actor (ADR-0107 point 7).
actor ActivityLoader {

    struct Batch: Sendable {
        var rows: [ActivityRow]
        // Read back in time; the tail's do not count.
        var records: Int
        var hasMore: Bool
        var isCapped: Bool
        // The tail holds as many rows as a range may load, so the range loads again.
        var isTailFull: Bool
        // Higher in a later batch, which holds all that an earlier one of its range did.
        var revision: Int
        // The newest record read that may change the Machine picker's machines: a file's start, a machine made or
        // deleted.
        var machineChange: UInt64
        // The newest record read.
        var newest: UInt64
    }

    private enum Position {
        case history(Int)
        case fresh(Int)
    }

    private typealias Waiting = (text: String, parsed: AuditParsedLine, file: String, line: Int)

    private let audit: any AuditService
    private let paging: ActivityModel.Paging
    private let words: ActivityRow.Words
    private var since: Date?
    private var before: AuditCursor?
    private var end: AuditCursor?
    // Newest first, as pages back in time read them; the tail's, oldest first.
    private var history: [ActivityRow] = []
    private var fresh: [ActivityRow] = []
    private var calls: [UInt64: Position] = [:]
    // Results and job ends read before their call, by the call's seq.
    private var waiting: [UInt64: [Waiting]] = [:]
    private var records = 0
    private var reachedStart = false
    // A page that comes back after a new start belongs to the old range, and is dropped.
    private var generation = 0
    private var revision = 0
    private var machineChange: UInt64 = 0
    private var newest: UInt64 = 0

    init(audit: any AuditService, paging: ActivityModel.Paging, words: ActivityRow.Words) {
        self.audit = audit
        self.paging = paging
        self.words = words
    }

    var hasMore: Bool {
        !reachedStart && records < paging.maximumRecords
    }

    var tails: Bool {
        end != nil
    }

    func start(since: Date?) async throws -> Batch {
        generation += 1
        self.since = since
        before = nil
        end = nil
        history = []
        fresh = []
        calls = [:]
        waiting = [:]
        records = 0
        reachedStart = false
        return try await page(first: true)
    }

    func more() async throws -> Batch {
        guard hasMore else { return snapshot() }
        return try await page(first: false)
    }

    // At the range's start or the cap, the results whose call was not read become rows.
    private func page(first: Bool) async throws -> Batch {
        let current = generation
        let page = try await audit.auditRecords(
            AuditQuery(since: since, newestFirst: true, before: before, limit: paging.pageSize))
        guard current == generation else { throw CancellationError() }
        if first {
            end = page.end
        }
        for entry in page.entries {
            take(entry, backward: true)
        }
        before = page.next
        reachedStart = page.next == nil
        if !hasMore {
            settle()
        }
        return snapshot()
    }

    // A forward page after the trail's end, which waits for what comes; nil once the wait ended with nothing.
    func tail(wait: Duration) async throws -> Batch? {
        guard let after = end else { return nil }
        let current = generation
        let page = try await audit.auditRecords(AuditQuery(after: after, wait: wait))
        guard current == generation else { return nil }
        end = page.end ?? page.next ?? after
        guard !page.entries.isEmpty else { return nil }
        for entry in page.entries {
            take(entry, backward: false)
        }
        return snapshot()
    }

    private func snapshot() -> Batch {
        revision += 1
        return Batch(
            rows: fresh.reversed() + history, records: records, hasMore: hasMore,
            isCapped: !reachedStart && records >= paging.maximumRecords,
            isTailFull: fresh.count >= paging.maximumRecords, revision: revision, machineChange: machineChange,
            newest: newest)
    }

    // Read back in time, a result comes before its call; read forward, after it.
    private func take(_ entry: AuditEntry, backward: Bool) {
        if backward {
            records += 1
        }
        guard case .success(let parsed) = AuditLine.parse(Data(entry.text.utf8)) else {
            add(ActivityRow(file: entry.file, line: entry.line, text: entry.text, words: words), backward: backward)
            return
        }
        let record = parsed.record
        newest = max(newest, record.seq)
        if record.type == .file || (record.type == .event && ["created", "deleted"].contains(record.op)) {
            machineChange = max(machineChange, record.seq)
        }
        if let ref = record.ref, record.type == .result || record.type == .job {
            switch calls[ref] {
            case .history(let index):
                history[index].join(entry.text, parsed)
            case .fresh(let index):
                fresh[index].join(entry.text, parsed)
            case nil where backward:
                waiting[ref, default: []].append((entry.text, parsed, entry.file, entry.line))
            case nil:
                add(
                    ActivityRow(file: entry.file, line: entry.line, text: entry.text, parsed: parsed, words: words),
                    backward: false)
            }
            return
        }
        var row = ActivityRow(file: entry.file, line: entry.line, text: entry.text, parsed: parsed, words: words)
        if record.type == .call {
            for found in (waiting.removeValue(forKey: record.seq) ?? []).reversed() {
                row.join(found.text, found.parsed)
            }
        }
        let position = add(row, backward: backward)
        if record.type == .call {
            calls[record.seq] = position
        }
    }

    @discardableResult
    private func add(_ row: ActivityRow, backward: Bool) -> Position {
        if backward {
            history.append(row)
            return .history(history.count - 1)
        }
        fresh.append(row)
        return .fresh(fresh.count - 1)
    }

    private func settle() {
        for found in waiting.values.flatMap(\.self).sorted(by: { $0.parsed.record.seq > $1.parsed.record.seq }) {
            history.append(
                ActivityRow(file: found.file, line: found.line, text: found.text, parsed: found.parsed, words: words))
        }
        waiting = [:]
    }
}

// Filtering and sorting run off the main actor; only the newest listing shows (ADR-0107 point 7).
@MainActor
@Observable
public final class ActivityModel {
    // Verify Trail…: osmatesd checks every record, the chain between them and the heads it logged (ADR-0098 point 11).
    public enum Verification: Sendable {
        case checking
        case done(AuditVerification)
        case failed(any Error)
    }

    public struct Timing: Sendable {
        public var tail: Duration
        public var retry: Duration
        // The tail changes the table at most once this often: what comes meanwhile shows with the next change.
        public var coalesce: Duration

        public init(
            tail: Duration = .seconds(25), retry: Duration = .seconds(2), coalesce: Duration = .milliseconds(250)
        ) {
            self.tail = tail
            self.retry = retry
            self.coalesce = coalesce
        }
    }

    // Records a page, the most a range loads, and when the next page loads: near the table's end, and while fewer
    // rows than `wanted` match.
    public struct Paging: Sendable {
        public var pageSize: Int
        public var maximumRecords: Int
        public var nearEnd: Int
        public var wanted: Int

        public init(
            pageSize: Int = AuditQuery.maximumLimit, maximumRecords: Int = 100_000, nearEnd: Int = 50,
            wanted: Int = 200
        ) {
            self.pageSize = pageSize
            self.maximumRecords = maximumRecords
            self.nearEnd = nearEnd
            self.wanted = wanted
        }
    }

    // A new range loads again; the window's task follows `filter.range`.
    public var filter = ActivityFilter() {
        didSet {
            if filter != oldValue {
                publish()
            }
        }
    }
    public var sort = ActivitySort.newestFirst {
        didSet {
            if sort != oldValue {
                publish()
            }
        }
    }
    public private(set) var listing = ActivityListing.empty
    public var rows: [ActivityRow] { listing.rows }
    // The generation of the listing last asked for, which the table has caught up with once it shows it.
    public var newestListing: Int { asked }
    public private(set) var isLoading = false
    public private(set) var records = 0
    // Rows loaded before the filters: none means the range holds no activity.
    public private(set) var loadedRows = 0
    public private(set) var hasMore = false
    // 100,000 records read and the range holds more.
    public private(set) var isCapped = false
    public private(set) var isLoaded = false
    public private(set) var problem: (any Error)?
    // The library's machines, by identifier, and every machine the trail knows, for the Machine picker.
    public private(set) var library: [(id: VirtualMachineID, name: String)] = []
    public private(set) var audited: [AuditedMachine] = []
    // The last read of the trail's machines failed; the picker keeps those read before.
    public private(set) var machinesProblem: (any Error)?
    public private(set) var verification: Verification?
    // Counts the checks asked, so that one whose sheet closed or that another replaced changes nothing.
    @ObservationIgnored private var verifications = 0
    @ObservationIgnored private var all: [ActivityRow] = []
    @ObservationIgnored private let loader: ActivityLoader
    @ObservationIgnored private let audit: any AuditService
    @ObservationIgnored private let machineService: any VirtualMachineService
    @ObservationIgnored private let recordingService: any RecordingService
    @ObservationIgnored private let timing: Timing
    @ObservationIgnored private let paging: Paging
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var recordingList: [RecordingSummary]?
    @ObservationIgnored private var tailShown: ContinuousClock.Instant?
    @ObservationIgnored private var shownRevision = 0
    // The listing last asked for, and the task that makes it.
    @ObservationIgnored private var asked = 0
    @ObservationIgnored private var making: Task<Void, Never>?
    // Activity showed, so the picker wants the trail's machines.
    @ObservationIgnored private var machinesWanted = false
    @ObservationIgnored private var machinesHeld = MachinesHeld.nothing
    @ObservationIgnored private var machinesRead: Task<Void, Never>?
    // The newest record loaded that may change the picker's machines, the newest loaded, and the first page's newest.
    @ObservationIgnored private var machineChange: UInt64 = 0
    @ObservationIgnored private var newestRecord: UInt64?
    @ObservationIgnored private var firstPageNewest: UInt64?

    // The trail the picker's machines were read from.
    private enum MachinesHeld {
        case nothing
        // Read before any page: Activity starts both at once, so it holds what the first page reads.
        case firstPage
        case upTo(UInt64)
    }

    // `words` are the views' words for a row's Action and From, which search and sort read too.
    public init(
        audit: any AuditService, machines: any VirtualMachineService, recordings: any RecordingService,
        timing: Timing = Timing(), paging: Paging = Paging(), words: ActivityRow.Words = .raw,
        now: @escaping @Sendable () -> Date = { .now }
    ) {
        self.audit = audit
        machineService = machines
        recordingService = recordings
        self.timing = timing
        self.paging = paging
        self.now = now
        loader = ActivityLoader(audit: audit, paging: paging, words: words)
    }

    // The range's first page, then more while fewer than `wanted` rows match.
    public func load() async {
        generation += 1
        let current = generation
        isLoading = true
        recordingList = nil
        do {
            await readLibrary()
            let batch = try await loader.start(since: filter.range.start(now: now()))
            guard current == generation else { return }
            await take(batch)
            problem = nil
            isLoaded = true
            if machinesProblem != nil {
                Task { await readMachines() }
            }
            try await fill(current)
        } catch is CancellationError {
            return
        } catch {
            guard current == generation else { return }
            problem = error
        }
        if current == generation {
            isLoading = false
        }
    }

    // A machine a link asked for before the library was read takes its name once it is.
    private func readLibrary() async {
        library = (try? await machineService.virtualMachines().map { ($0.id, $0.name) }) ?? library
        if var machine = filter.machine, let id = machine.id {
            machine.names.formUnion(library.filter { $0.id == id }.map(\.name))
            if machine != filter.machine {
                filter.machine = machine
            }
        }
    }

    // The table showed the row at `index`: near its end, the next page loads.
    public func rowShown(at index: Int) async {
        guard hasMore, !isLoading, index >= rows.count - paging.nearEnd else { return }
        await loadMore()
    }

    // After a filter or a search changed, while fewer than `wanted` rows match.
    public func fill() async {
        await waitForRows()
        guard rows.count < paging.wanted else { return }
        await loadMore()
    }

    public func loadMore() async {
        guard hasMore, !isLoading else { return }
        let current = generation
        isLoading = true
        do {
            await take(try await loader.more())
            try await fill(current)
        } catch is CancellationError {
        } catch {
            problem = error
        }
        if current == generation {
            isLoading = false
        }
    }

    private func fill(_ current: Int) async throws {
        while current == generation, hasMore, rows.count < paging.wanted, !Task.isCancelled {
            await take(try await loader.more())
        }
    }

    // While the section shows and some of its window is on screen: a page after the trail's end that waits for what
    // comes. An error, as osmatesd restarting, reloads, and a reload that failed is tried again.
    public func tail() async {
        while !Task.isCancelled {
            do {
                guard await loader.tails else {
                    try await Task.sleep(for: timing.retry)
                    if problem != nil, !isLoading {
                        await load()
                    }
                    continue
                }
                if let batch = try await loader.tail(wait: timing.tail), let shown = try await coalesced(batch) {
                    await take(shown)
                    if shown.isTailFull {
                        await load()
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                try? await Task.sleep(for: timing.retry)
                guard !Task.isCancelled else { return }
                await load()
            }
        }
    }

    // Pages that come within `coalesce` of the tail's last change join this one; a load meanwhile shows them itself.
    private func coalesced(_ batch: ActivityLoader.Batch) async throws -> ActivityLoader.Batch? {
        var batch = batch
        if let tailShown {
            let wait = timing.coalesce - (ContinuousClock.now - tailShown)
            if wait > .zero {
                let current = generation
                try await Task.sleep(for: wait)
                while !Task.isCancelled, let next = try await loader.tail(wait: .zero) {
                    batch = next
                }
                try Task.checkCancellation()
                guard current == generation else { return nil }
            }
        }
        tailShown = .now
        return batch
    }

    // A batch that comes back after a later one, as the tail's after a page loaded while it waited, is dropped.
    private func take(_ batch: ActivityLoader.Batch) async {
        if firstPageNewest == nil {
            firstPageNewest = batch.newest
            if case .firstPage = machinesHeld {
                machinesHeld = .upTo(batch.newest)
            }
        }
        newestRecord = max(newestRecord ?? 0, batch.newest)
        if batch.machineChange > machineChange {
            machineChange = batch.machineChange
            if machinesWanted, machinesStale {
                Task { await readMachines() }
            }
        }
        guard batch.revision > shownRevision else { return }
        shownRevision = batch.revision
        all = batch.rows
        loadedRows = batch.rows.count
        records = batch.records
        hasMore = batch.hasMore
        isCapped = batch.isCapped
        publish()
        await waitForRows()
    }

    // Each change asks for a listing; one asked for later stops the one before it, which never shows.
    private func publish() {
        asked += 1
        let generation = asked
        let (all, filter, sort, shown, today) = (all, filter, sort, listing, now())
        making?.cancel()
        making = Task {
            let made = await ActivityListing.make(
                from: all, filter: filter, sort: sort, today: today, after: shown, generation: generation)
            if let made, generation == asked {
                listing = made
            }
        }
    }

    // Until the rows show the filter, the sort and the rows loaded as they are now.
    public func waitForRows() async {
        while listing.generation != asked, let making {
            await making.value
        }
    }

    // Midnight or a time zone change: every row's time reads against the new day, though no row changed.
    public func dayChanged() {
        guard !Calendar.current.isDate(now(), inSameDayAs: listing.today) else { return }
        publish()
    }

    // MARK: - The Machine picker and From menu

    // Every machine the trail knows, whatever the range and the pages loaded: read once Activity shows,
    // and again once a page or the tail reads a file's start or a machine made or deleted newer than the trail the
    // last read held. A failed read keeps the machines read before, and is tried again with the next such record, a
    // load or Try Again.
    public func readMachines() async {
        machinesWanted = true
        if machinesRead == nil, machinesStale {
            machinesRead = Task {
                await readStaleMachines()
                machinesRead = nil
            }
        }
        await machinesRead?.value
    }

    private var machinesStale: Bool {
        switch machinesHeld {
        case .nothing: true
        case .firstPage: false
        case .upTo(let seq): machineChange > seq
        }
    }

    private func readStaleMachines() async {
        while machinesStale {
            let start = newestRecord
            await readLibrary()
            do {
                audited = try await audit.auditMachines()
            } catch {
                machinesProblem = error
                return
            }
            machinesProblem = nil
            machinesHeld = (start ?? firstPageNewest).map(MachinesHeld.upTo) ?? .firstPage
        }
    }

    public var machines: MachineFilter {
        MachineFilter(library: library, audited: audited)
    }

    // A filter by a machine the picker no longer lists stays chosen until the person changes it; one by names alone,
    // as a record without an identifier gives, shows the machine the picker knows by one of them, or else the name.
    public var machineChoice: MachineFilter.Choice {
        get {
            guard let machine = filter.machine else { return .all }
            guard let id = machine.id ?? known(named: machine.names)?.id else {
                return machine.names.sorted().first.map(MachineFilter.Choice.named) ?? .all
            }
            let choice = machines.choice(for: id)
            guard case .machine(var shown) = choice, shown.names.isEmpty else { return choice }
            shown.names = machine.names.sorted()
            return .machine(shown)
        }
        set {
            switch newValue {
            case .all: filter.machine = nil
            case .machine(let machine): show(machine: machine.id, names: Set(machine.names))
            case .named(let name): show(machine: nil, names: [name])
            }
        }
    }

    // The agents' clients in loaded rows, by the first record of each.
    public var clients: [AuditActor] { listing.clients }

    public func show(machine id: VirtualMachineID?, names: Set<String>) {
        filter.machine = ActivityFilter.Machine(id: id, names: names)
    }

    // A row's machine, with every name the trail and the library know for it.
    public func show(_ machine: AuditMachine) {
        let names = Set(machine.name.map { [$0] } ?? [])
        let id = machine.id ?? known(named: names)?.id
        guard let id, case .machine(let known) = machines.choice(for: id) else {
            show(machine: id, names: names)
            return
        }
        show(machine: id, names: names.union(known.names))
    }

    private func known(named names: Set<String>) -> MachineFilter.Machine? {
        for case .machine(let machine) in machines.choices where !names.isDisjoint(with: machine.names) {
            return machine
        }
        return nil
    }

    // A menu, a link or another window asked for this machine's records, or every machine's.
    public func navigate(to id: VirtualMachineID?) {
        let names: Set<String> =
            if case .machine(let known) = id.map(machines.choice(for:)) { Set(known.names) } else { [] }
        filter = filter.navigated(to: id.map { ActivityFilter.Machine(id: $0, names: names) })
    }

    // MARK: - Verify Trail…

    // A copy kept elsewhere stays the command line's: reading Time Machine's needs Full Disk Access.
    public func verify() async {
        verifications += 1
        let asked = verifications
        verification = .checking
        let result: Verification?
        do {
            result = .done(try await audit.verifyAudit())
        } catch is CancellationError {
            result = nil
        } catch {
            result = .failed(error)
        }
        guard asked == verifications else { return }
        verification = result
    }

    // The sheet closed: a check still running is forgotten.
    public func endVerification() {
        verifications += 1
        verification = nil
    }

    // MARK: - Show in Recording

    // The recording of the row's machine and session whose span holds the row's time.
    public func recording(for row: ActivityRow) async -> RecordingSummary? {
        guard let session = row.actor?.session, let time = row.time, let machine = row.machine else { return nil }
        if recordingList == nil {
            recordingList = try? await recordingService.recordings(machine: nil)
        }
        return recordingList?.first { summary in
            summary.session == session && (machine.id.map { $0 == summary.machine } ?? (machine.name == summary.name))
                && summary.opened <= time && (summary.closed.map { time <= $0 } ?? true)
        }
    }

    // The recording's step that holds the row's record, as the recording numbers its steps.
    public func step(of row: ActivityRow, in recording: RecordingID) async -> Int? {
        guard let seq = row.seq,
            let export = try? await RecordingTrajectory(recordings: recordingService, audit: audit).build(
                recording, paths: .relative)
        else { return nil }
        return export.document.steps.first { step in
            let extra = step.extra?.osmates
            return extra?.seq == seq || extra?.requests?.contains { $0.seq == seq } == true
        }?.stepID
    }
}
