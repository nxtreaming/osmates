import Foundation
import OSMatesDomain

// The column the table is sorted by; ties keep the trail's order, newest first.
public struct ActivitySort: Hashable, Sendable {
    public enum Key: String, CaseIterable, Hashable, Sendable {
        case time, machine, from, action, outcome
    }

    public var key: Key
    public var ascending: Bool

    public init(_ key: Key, ascending: Bool) {
        self.key = key
        self.ascending = ascending
    }

    public static let newestFirst = ActivitySort(.time, ascending: false)

    func ordered(_ first: ActivityRow, _ second: ActivityRow) -> Bool {
        let order: ComparisonResult =
            switch key {
            case .time: Self.compare(first.sortTime, second.sortTime)
            case .machine: first.sortMachine.localizedStandardCompare(second.sortMachine)
            case .from: first.from.localizedStandardCompare(second.from)
            case .action: first.action.localizedStandardCompare(second.action)
            case .outcome: Self.compare(first.sortOutcome, second.sortOutcome)
            }
        return ascending ? order == .orderedAscending : order == .orderedDescending
    }

    private static func compare<Value: Comparable>(_ first: Value, _ second: Value) -> ComparisonResult {
        first < second ? .orderedAscending : first > second ? .orderedDescending : .orderedSame
    }
}

// Made off the main actor; `change` tells the table to reload all rows or some. A page read further back, while the
// filters and the sort stay, is filtered alone and joins the rows shown (ADR-0107 point 7).
public struct ActivityListing: Sendable {
    public enum Change: Equatable, Sendable {
        // Other rows, or the same in another order.
        case rows
        // The same rows in the same order; these changed, as a call its result joined.
        case contents(IndexSet)
        // The same rows in the same order with others above and below, as the tail and a page further back bring.
        case added(above: Int, below: Int, changed: IndexSet)
    }

    // A machine with an identifier in loaded rows: its names, newest first, and its newest row that made or deleted it.
    public struct SeenMachine: Hashable, Sendable {
        public var names: [String] = []
        public var lifecycle: ActivityRow.Lifecycle?
    }

    public let rows: [ActivityRow]
    // The day the Time column reads rows against: a new one changes every row.
    public let today: Date
    // Higher for each listing made; the table shows a listing once.
    public let generation: Int
    // How the rows differ from those of the listing of generation `after`, shown when this one was made.
    public let change: Change
    public let after: Int
    // The agents' clients in every loaded row, by the first record of each, for the From menu.
    public let clients: [AuditActor]
    // Every loaded row's machine, which names the machine chosen and finds a row's machine by its names.
    public let machines: [VirtualMachineID: SeenMachine]
    // What it was made from: the filters, the sort, and the loaded rows by the model's count of their replacements
    // whole, their pages read back in time, the tail's rows and the rows a join replaced.
    let filter: ActivityFilter
    let sort: ActivitySort
    let epoch: Int
    let pages: Int
    let freshCount: Int
    let replaced: Int
    // The loaded rows its making read: a page read further back reads only its own.
    let rowsRead: Int
    private let positions: [ActivityRow.ID: Int]

    public static let empty = ActivityListing(
        rows: [], today: .distantPast, generation: 0, change: .rows, after: 0, clients: [], machines: [:],
        filter: ActivityFilter(), sort: .newestFirst, epoch: 0, pages: 0, freshCount: 0, replaced: 0, rowsRead: 0,
        positions: [:])

    public func index(of id: ActivityRow.ID) -> Int? {
        positions[id]
    }

    public subscript(id: ActivityRow.ID?) -> ActivityRow? {
        id.flatMap { positions[$0] }.map { rows[$0] }
    }

    // The clients and machines of the rows read so far, newest first.
    private struct Seen {
        var clients: [AuditActor] = []
        var known: Set<String> = []
        var machines: [VirtualMachineID: SeenMachine] = [:]

        init() {}

        init(_ listing: ActivityListing) {
            clients = listing.clients
            known = Set(listing.clients.compactMap(\.client))
            machines = listing.machines
        }

        mutating func take(_ row: ActivityRow) {
            if row.isAgent, let actor = row.actor, let client = actor.client, known.insert(client).inserted {
                clients.append(actor)
            }
            guard let id = row.machine?.id else { return }
            let seen = machines[id]
            let name = row.machine?.name.flatMap { seen?.names.contains($0) == true ? nil : $0 }
            let lifecycle = seen?.lifecycle == nil ? row.lifecycle : nil
            guard seen == nil || name != nil || lifecycle != nil else { return }
            var machine = seen ?? SeenMachine()
            if let name {
                machine.names.append(name)
            }
            if let lifecycle {
                machine.lifecycle = lifecycle
            }
            machines[id] = machine
        }
    }

    // Nil once a later listing was asked for, which this one's work would only delay.
    @concurrent
    static func make(
        from loaded: ActivityRows, epoch: Int, filter: ActivityFilter, sort: ActivitySort, today: Date,
        after shown: ActivityListing, generation: Int
    ) async -> ActivityListing? {
        let matcher = filter.matcher()
        var matching: [ActivityRow] = []
        var seen = Seen()
        var read = 0
        var isCancelled = false
        loaded.forEachNewestFirst { row in
            if read % 4096 == 0, Task.isCancelled {
                isCancelled = true
                return false
            }
            read += 1
            if matcher.matches(row) {
                matching.append(row)
            }
            seen.take(row)
            return true
        }
        guard !isCancelled else { return nil }
        if sort != .newestFirst {
            matching.sort(by: sort.ordered)
        }
        guard !Task.isCancelled else { return nil }
        let positions = positions(of: matching)
        return ActivityListing(
            rows: matching, today: today, generation: generation,
            change: change(from: shown, to: matching, at: positions, today: today), after: shown.generation,
            clients: seen.clients, machines: seen.machines, filter: filter, sort: sort, epoch: epoch,
            pages: loaded.history.count, freshCount: loaded.freshCount, replaced: loaded.replaced, rowsRead: read,
            positions: positions)
    }

    // Pages read back in time after the shown listing's, whose rows come after its rows in the trail's order.
    @concurrent
    static func appending(_ pages: [[ActivityRow]], to shown: ActivityListing, generation: Int) async
        -> ActivityListing?
    {
        let matcher = shown.filter.matcher()
        var added: [ActivityRow] = []
        var seen = Seen(shown)
        var read = 0
        for page in pages {
            for row in page {
                if read % 4096 == 0, Task.isCancelled { return nil }
                read += 1
                if matcher.matches(row) {
                    added.append(row)
                }
                seen.take(row)
            }
        }
        var rows = shown.rows
        var positions = shown.positions
        var change = Change.contents([])
        if !added.isEmpty, shown.sort == .newestFirst {
            positions.reserveCapacity(rows.count + added.count)
            for (offset, row) in added.enumerated() {
                positions[row.id] = rows.count + offset
            }
            rows += added
            change = .added(above: 0, below: added.count, changed: [])
        } else if !added.isEmpty {
            rows = merged(rows, added.sorted(by: shown.sort.ordered), by: shown.sort)
            positions = Self.positions(of: rows)
            change = .rows
        }
        guard !Task.isCancelled else { return nil }
        return ActivityListing(
            rows: rows, today: shown.today, generation: generation,
            change: change, after: shown.generation, clients: seen.clients,
            machines: seen.machines, filter: shown.filter, sort: shown.sort, epoch: shown.epoch,
            pages: shown.pages + pages.count, freshCount: shown.freshCount, replaced: shown.replaced, rowsRead: read,
            positions: positions)
    }

    // On a tie the row shown first stays first: it is the newer.
    private static func merged(_ shown: [ActivityRow], _ added: [ActivityRow], by sort: ActivitySort) -> [ActivityRow] {
        var rows: [ActivityRow] = []
        rows.reserveCapacity(shown.count + added.count)
        var next = (shown: 0, added: 0)
        while next.shown < shown.count, next.added < added.count {
            if sort.ordered(added[next.added], shown[next.shown]) {
                rows.append(added[next.added])
                next.added += 1
            } else {
                rows.append(shown[next.shown])
                next.shown += 1
            }
        }
        rows += shown[next.shown...]
        rows += added[next.added...]
        return rows
    }

    private static func positions(of rows: [ActivityRow]) -> [ActivityRow.ID: Int] {
        var positions: [ActivityRow.ID: Int] = [:]
        positions.reserveCapacity(rows.count)
        for (index, row) in rows.enumerated() {
            positions[row.id] = index
        }
        return positions
    }

    // The shown rows, when all of them are still here in a run of their own, keep their places in the table.
    private static func change(
        from shown: ActivityListing, to rows: [ActivityRow], at positions: [ActivityRow.ID: Int], today: Date
    ) -> Change {
        guard let first = shown.rows.first else { return rows.isEmpty ? .contents([]) : .rows }
        guard let start = positions[first.id], start + shown.rows.count <= rows.count,
            zip(shown.rows, rows[start...]).allSatisfy({ $0.id == $1.id })
        else { return .rows }
        let kept = start..<(start + shown.rows.count)
        let sameDay = Calendar.current.isDate(today, inSameDayAs: shown.today)
        let changed = IndexSet(kept.filter { !sameDay || rows[$0] != shown.rows[$0 - start] })
        guard kept != rows.indices else { return .contents(changed) }
        return .added(above: start, below: rows.count - kept.upperBound, changed: changed)
    }
}
