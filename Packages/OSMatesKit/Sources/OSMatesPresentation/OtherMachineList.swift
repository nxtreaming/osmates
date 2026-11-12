import Foundation
import OSMatesApplication
import OSMatesDomain

// Other Machine…'s rows: the trail's machines, newest made first, that hold every word searched in a name or the
// identifier, sorted by a column with ties in that order (ADR-0107 point 7).
public enum OtherMachineList {
    public enum Key: String, CaseIterable, Hashable, Sendable {
        case name, created, deleted, records
    }

    // Past this many machines the sheet has a search field.
    public static let searchedPast = 10

    public static func rows(_ machines: [AuditedMachine], search: String, sortedBy key: Key, ascending: Bool)
        -> [AuditedMachine]
    {
        let query = SearchQuery(search)
        var rows = query.isEmpty ? machines : machines.filter { query.matches($0.names + [$0.id.description]) }
        rows.sort { first, second in
            let order: ComparisonResult =
                switch key {
                case .name: name(of: first).localizedStandardCompare(name(of: second))
                case .created: compare(first.created ?? "", second.created ?? "")
                case .deleted: compare(first.deleted ?? "", second.deleted ?? "")
                case .records: compare(first.records, second.records)
                }
            return ascending ? order == .orderedAscending : order == .orderedDescending
        }
        return rows
    }

    public static func name(of machine: AuditedMachine) -> String {
        machine.names.first ?? machine.id.description
    }

    // The trail's RFC 3339 time.
    public static func date(_ time: String?) -> Date? {
        time.flatMap { try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse($0) }
    }

    private static func compare<Value: Comparable>(_ first: Value, _ second: Value) -> ComparisonResult {
        first < second ? .orderedAscending : first > second ? .orderedDescending : .orderedSame
    }
}
