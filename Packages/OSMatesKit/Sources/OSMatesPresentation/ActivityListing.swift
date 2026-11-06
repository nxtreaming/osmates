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
            case .from: first.sortFrom.localizedStandardCompare(second.sortFrom)
            case .action: first.sortAction.localizedStandardCompare(second.sortAction)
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
    // Higher for each listing made; the table shows a listing once.
    public let generation: Int
    // How the rows differ from those of the listing of generation `after`, shown when this one was made.
    public let change: Change
    public let after: Int
    // The agents' clients and the machines the library no longer has, in every loaded row, for the toolbar's menus.
    public let clients: [String]
    public let goneMachines: [ActivityFilter.Machine]
    private let positions: [ActivityRow.ID: Int]

    public static let empty = ActivityListing(
        rows: [], generation: 0, change: .rows, after: 0, clients: [], goneMachines: [], positions: [:])

    public func index(of id: ActivityRow.ID) -> Int? {
        positions[id]
    }

    public subscript(id: ActivityRow.ID?) -> ActivityRow? {
        id.flatMap { positions[$0] }.map { rows[$0] }
    }

    // Nil once a later listing was asked for, which this one's work would only delay.
    @concurrent
    static func make(
        from all: [ActivityRow], filter: ActivityFilter, sort: ActivitySort, library: Set<VirtualMachineID>,
        after shown: ActivityListing, generation: Int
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
            rows: matching, generation: generation, change: change(from: shown.rows, to: matching),
            after: shown.generation, clients: clients(in: all), goneMachines: goneMachines(in: all, library: library),
            positions: positions)
    }

    private static func change(from shown: [ActivityRow], to rows: [ActivityRow]) -> Change {
        guard shown.count == rows.count, zip(shown, rows).allSatisfy({ $0.id == $1.id }) else { return .rows }
        return .contents(IndexSet(rows.indices.filter { shown[$0] != rows[$0] }))
    }

    private static func clients(in rows: [ActivityRow]) -> [String] {
        var seen: [String] = []
        var known: Set<String> = []
        for row in rows where row.isAgent {
            if let client = row.actor?.client, known.insert(client).inserted {
                seen.append(client)
            }
        }
        return seen
    }

    private static func goneMachines(in rows: [ActivityRow], library: Set<VirtualMachineID>)
        -> [ActivityFilter.Machine]
    {
        var found: [VirtualMachineID: Set<String>] = [:]
        var order: [VirtualMachineID] = []
        for row in rows {
            guard let id = row.machine?.id, !library.contains(id) else { continue }
            if found[id] == nil {
                order.append(id)
                found[id] = []
            }
            if let name = row.machine?.name {
                found[id]?.insert(name)
            }
        }
        return order.map { ActivityFilter.Machine(id: $0, names: found[$0] ?? []) }
    }
}
