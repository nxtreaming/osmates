import AppKit
import OSMatesDomain
import OSMatesInterface
import OSMatesPresentation
import SwiftUI

// A SwiftUI Table diffed thousands of rows on the main thread and held the app (ADR-0107 point 7).
struct ActivityTable: NSViewRepresentable {
    let listing: ActivityListing
    @Binding var selection: ActivityRow.ID?
    @Binding var sort: ActivitySort
    let rowShown: (Int) -> Void
    let showSession: (String) -> Void
    let showMachine: (AuditMachine) -> Void

    static let columns = [
        ListingTable.Column(
            id: ActivitySort.Key.time.rawValue, title: String(localized: "Time"), minimumWidth: 140, width: 170,
            ascendingFirst: false, canHide: false),
        ListingTable.Column(
            id: ActivitySort.Key.machine.rawValue, title: String(localized: "Machine"), minimumWidth: 80, width: 120),
        ListingTable.Column(
            id: ActivitySort.Key.from.rawValue, title: String(localized: "From"), minimumWidth: 100, width: 180),
        ListingTable.Column(
            id: ActivitySort.Key.action.rawValue, title: String(localized: "Action"), minimumWidth: 120, width: 220),
        ListingTable.Column(
            id: ActivitySort.Key.outcome.rawValue, title: String(localized: "Outcome"), minimumWidth: 90, width: 110),
    ]

    func makeCoordinator() -> ListingTable {
        let table = ListingTable(
            columns: Self.columns, sortedBy: sort.key.rawValue, ascending: sort.ascending,
            autosaveName: "agents.activity.table")
        table.tableView.setAccessibilityLabel(AgentText.section(.activity))
        table.tableView.setAccessibilityIdentifier("agents.activity.table")
        return table
    }

    func makeNSView(context: Context) -> NSScrollView {
        context.coordinator.scrollView
    }

    func updateNSView(_ view: NSScrollView, context: Context) {
        let table = context.coordinator
        table.selected = { id in
            if selection != id {
                selection = id
            }
        }
        table.sorted = { column, ascending in
            if let key = ActivitySort.Key(rawValue: column) {
                sort = ActivitySort(key, ascending: ascending)
            }
        }
        table.rowShown = rowShown
        table.copied = { index in Self.copied(listing.rows[index]) }
        table.menu = { index in menu(for: listing.rows[index]) }
        table.sort(by: sort.key.rawValue, ascending: sort.ascending)
        table.show(Self.rows(of: listing))
        table.select(selection)
        #if DEBUG
            TestActivityJournal.shared?.tableShowed(table, listing: listing)
        #endif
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
            index: { listing.index(of: $0) }, cell: { index, column in cell(rows[index], column) },
            label: { index in label(of: rows[index]) })
    }

    private static func cell(_ row: ActivityRow, _ column: String) -> ListingTable.Cell {
        switch ActivitySort.Key(rawValue: column) {
        case .time: .text(ActivityText.time(row.time))
        case .machine: .text(ActivityText.machine(row.machine))
        case .from: .text(ActivityText.from(row.actor))
        case .action: .text(ActivityText.action(row))
        case .outcome:
            .symbol(
                ActivityText.symbol(row.outcome), text: ActivityText.outcome(row.outcome), isProblem: row.isProblem)
        case nil: .text("")
        }
    }

    // VoiceOver reads a row as one line.
    private static func label(of row: ActivityRow) -> String {
        [
            ActivityText.time(row.time), ActivityText.machine(row.machine), ActivityText.from(row.actor),
            ActivityText.action(row), ActivityText.outcome(row.outcome),
        ]
        .filter { !$0.isEmpty }.joined(separator: ", ")
    }

    // The trail's own lines, as the inspector's Copy Records gives them.
    static func copied(_ row: ActivityRow) -> String {
        row.lines.joined(separator: "\n") + "\n"
    }

    private func menu(for row: ActivityRow) -> [[ListingTable.MenuItem]] {
        var showing: [ListingTable.MenuItem] = []
        if let session = row.actor?.session {
            showing.append(ListingTable.MenuItem(String(localized: "Show This Session")) { showSession(session) })
        }
        if let machine = row.machine {
            showing.append(
                ListingTable.MenuItem(String(localized: "Show This Machine’s Records")) { showMachine(machine) })
        }
        let copy = ListingTable.MenuItem(String(localized: "Copy Records")) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(Self.copied(row), forType: .string)
        }
        return [[copy], showing].filter { !$0.isEmpty }
    }
}
