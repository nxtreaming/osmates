import Foundation
import OSMatesDomain

// The rows loaded, a page each as the loader handed them: the tail's oldest first, then the range's newest first. A new
// page joins whole, so neither it nor a listing that reads these copies the rows before it (ADR-0107 point 7).
struct ActivityRows: Sendable {
    // Where the loader keeps a row: read back in time, 0 the newest, or by the tail, 0 the oldest.
    enum Place: Hashable, Sendable {
        case history(Int)
        case fresh(Int)
    }

    private(set) var history: [[ActivityRow]] = []
    private(set) var fresh: [[ActivityRow]] = []
    private var historyStarts: [Int] = []
    private var freshStarts: [Int] = []
    private(set) var historyCount = 0
    private(set) var freshCount = 0
    // Counts the rows replaced since the first page, as a call its result joined.
    private(set) var replaced = 0

    var count: Int {
        historyCount + freshCount
    }

    mutating func appendOlder(_ rows: [ActivityRow]) {
        guard !rows.isEmpty else { return }
        historyStarts.append(historyCount)
        history.append(rows)
        historyCount += rows.count
    }

    mutating func appendNewer(_ rows: [ActivityRow]) {
        guard !rows.isEmpty else { return }
        freshStarts.append(freshCount)
        fresh.append(rows)
        freshCount += rows.count
    }

    // False when no row is loaded there.
    mutating func replace(_ place: Place, with row: ActivityRow) -> Bool {
        switch place {
        case .history(let index):
            guard index < historyCount else { return false }
            let page = Self.page(of: index, starts: historyStarts)
            history[page][index - historyStarts[page]] = row
        case .fresh(let index):
            guard index < freshCount else { return false }
            let page = Self.page(of: index, starts: freshStarts)
            fresh[page][index - freshStarts[page]] = row
        }
        replaced += 1
        return true
    }

    // The last page that starts at or before the row.
    private static func page(of index: Int, starts: [Int]) -> Int {
        var low = 0
        var high = starts.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if starts[middle] <= index {
                low = middle
            } else {
                high = middle - 1
            }
        }
        return low
    }

    // Newest first, until `body` returns false.
    func forEachNewestFirst(_ body: (ActivityRow) -> Bool) {
        for page in fresh.reversed() {
            for row in page.reversed() where !body(row) {
                return
            }
        }
        for page in history {
            for row in page where !body(row) {
                return
            }
        }
    }
}
