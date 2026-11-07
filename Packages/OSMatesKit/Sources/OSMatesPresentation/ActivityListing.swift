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

// Made off the main actor; `change` tells the table to reload all rows or some (ADR-0107 point 7).
public struct ActivityListing: Sendable {
    public enum Change: Equatable, Sendable {
        // Other rows, or the same in another order.
        case rows
        // The same rows in the same order; these changed, as a call its result joined.
        case contents(IndexSet)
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
    private let positions: [ActivityRow.ID: Int]

    public static let empty = ActivityListing(
        rows: [], today: .distantPast, generation: 0, change: .rows, after: 0, clients: [], positions: [:])

    public func index(of id: ActivityRow.ID) -> Int? {
        positions[id]
    }

    public subscript(id: ActivityRow.ID?) -> ActivityRow? {
        id.flatMap { positions[$0] }.map { rows[$0] }
    }

    // Nil once a later listing was asked for, which this one's work would only delay.
    @concurrent
    static func make(
        from all: [ActivityRow], filter: ActivityFilter, sort: ActivitySort, today: Date, after shown: ActivityListing,
        generation: Int
    ) async -> ActivityListing? {
        let matcher = filter.matcher()
        var matching: [ActivityRow] = []
        for (index, row) in all.enumerated() {
            if index % 4096 == 0, Task.isCancelled { return nil }
            if matcher.matches(row) {
                matching.append(row)
            }
        }
        if sort != .newestFirst {
            matching.sort(by: sort.ordered)
        }
        guard !Task.isCancelled else { return nil }
        var positions: [ActivityRow.ID: Int] = [:]
        positions.reserveCapacity(matching.count)
        for (index, row) in matching.enumerated() {
            positions[row.id] = index
        }
        return ActivityListing(
            rows: matching, today: today, generation: generation,
            change: change(from: shown, to: matching, today: today), after: shown.generation, clients: clients(in: all),
            positions: positions)
    }

    private static func change(from shown: ActivityListing, to rows: [ActivityRow], today: Date) -> Change {
        guard shown.rows.count == rows.count, zip(shown.rows, rows).allSatisfy({ $0.id == $1.id }) else {
            return .rows
        }
        guard Calendar.current.isDate(today, inSameDayAs: shown.today) else { return .contents(IndexSet(rows.indices)) }
        return .contents(IndexSet(rows.indices.filter { shown.rows[$0] != rows[$0] }))
    }

    private static func clients(in rows: [ActivityRow]) -> [AuditActor] {
        var seen: [AuditActor] = []
        var known: Set<String> = []
        for row in rows where row.isAgent {
            if let actor = row.actor, let client = actor.client, known.insert(client).inserted {
                seen.append(actor)
            }
        }
        return seen
    }
}
