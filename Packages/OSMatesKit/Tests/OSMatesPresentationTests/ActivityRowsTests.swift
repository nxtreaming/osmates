import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesPresentation

// The rows a page each, as the loader handed them: newest first across the tail's pages and the range's, and a row
// replaced where the loader keeps it (ADR-0107 point 7).
@Suite struct ActivityRowsTests {
    func rows(_ name: String, _ count: Int) -> [ActivityRow] {
        (0..<count).map { ActivityRow(file: name, line: $0, text: "\(name) \($0)") }
    }

    func newestFirst(_ rows: ActivityRows) -> [String] {
        var ids: [String] = []
        rows.forEachNewestFirst { row in
            ids.append(row.id)
            return true
        }
        return ids
    }

    @Test func readsNewestFirstAndReplacesInPlace() {
        var loaded = ActivityRows()
        loaded.appendOlder(rows("h1", 3))
        loaded.appendOlder([])
        loaded.appendOlder(rows("h2", 2))
        loaded.appendNewer(rows("f1", 2))
        loaded.appendNewer(rows("f2", 1))
        #expect(loaded.count == 8 && loaded.history.count == 2 && loaded.fresh.count == 2)
        #expect(newestFirst(loaded) == ["f2:0", "f1:1", "f1:0", "h1:0", "h1:1", "h1:2", "h2:0", "h2:1"])
        let history = loaded.replace(.history(3), with: ActivityRow(file: "x", line: 0, text: "x"))
        let fresh = loaded.replace(.fresh(2), with: ActivityRow(file: "y", line: 0, text: "y"))
        let past = loaded.replace(.history(5), with: ActivityRow(file: "z", line: 0, text: "z"))
        #expect(history && fresh && !past)
        #expect(loaded.replaced == 2)
        #expect(newestFirst(loaded) == ["y:0", "f1:1", "f1:0", "h1:0", "h1:1", "h1:2", "x:0", "h2:1"])
    }
}
