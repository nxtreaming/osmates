import AppKit
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// A SwiftUI Table diffed thousands of rows on the main thread and held the app (ADR-0107 point 7).
public struct ActivityTable: NSViewRepresentable {
    @Environment(\.agentsHandlers) private var handlers
    let listing: ActivityListing
    @Binding var selection: ActivityRow.ID?
    @Binding var sort: ActivitySort
    let rowShown: (Int) -> Void
    let showSession: (String) -> Void
    let showMachine: (AuditMachine) -> Void
    // The model whose rows it shows: its next section takes the table this one leaves.
    let model: AnyObject

    static var columns: [ListingTable.Column] {
        [
            ListingTable.Column(
                id: ActivitySort.Key.time.rawValue, title: String(localized: "Time", bundle: .module),
                minimumWidth: 70, width: 120, ascendingFirst: false, canHide: false),
            ListingTable.Column(
                id: ActivitySort.Key.machine.rawValue, title: String(localized: "Machine", bundle: .module),
                minimumWidth: 70, width: 100),
            ListingTable.Column(
                id: ActivitySort.Key.from.rawValue, title: String(localized: "From", bundle: .module),
                minimumWidth: 100, width: 190),
            ListingTable.Column(
                id: ActivitySort.Key.action.rawValue, title: String(localized: "Action", bundle: .module),
                minimumWidth: 120, width: 200),
            ListingTable.Column(
                id: ActivitySort.Key.outcome.rawValue, title: String(localized: "Outcome", bundle: .module),
                minimumWidth: 80, width: 100),
        ]
    }

    public final class Coordinator {
        let table: ListingTable
        weak var model: AnyObject?

        init(_ table: ListingTable, model: AnyObject) {
            self.table = table
            self.model = model
        }
    }

    private struct Kept {
        weak var model: AnyObject?
        let table: ListingTable
    }

    // The table of a section the person left, by its model: opening Activity again shows the rows that table has
    // instead of making each row's views again.
    @MainActor private static var kept: [ObjectIdentifier: Kept] = [:]

    public func makeCoordinator() -> Coordinator {
        if let kept = Self.kept.removeValue(forKey: ObjectIdentifier(model)), kept.model === model {
            return Coordinator(kept.table, model: model)
        }
        let table = ListingTable(
            columns: Self.columns, sortedBy: sort.key.rawValue, ascending: sort.ascending,
            autosaveName: "agents.activity.table")
        table.tableView.setAccessibilityLabel(LibraryWords.title(of: .activity))
        table.tableView.setAccessibilityIdentifier("agents.activity.table")
        return Coordinator(table, model: model)
    }

    public func makeNSView(context: Context) -> NSScrollView {
        context.coordinator.table.scrollView
    }

    public static func dismantleNSView(_ nsView: NSScrollView, coordinator: Coordinator) {
        kept = kept.filter { $0.value.model != nil }
        guard let model = coordinator.model else { return }
        kept[ObjectIdentifier(model)] = Kept(model: model, table: coordinator.table)
    }

    public func updateNSView(_ view: NSScrollView, context: Context) {
        let table = context.coordinator.table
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
        handlers.tableShowed(table, listing)
    }

    // Time reads against the listing's day, so a new day reloads every row's cells and label.
    public static func rows(of listing: ActivityListing) -> ListingTable.Rows {
        let (rows, today) = (listing.rows, listing.today)
        let change: (after: Int, ListingTable.Change)? =
            switch listing.change {
            case .rows: nil
            case .contents(let indexes): (listing.after, .contents(indexes))
            case .added(let above, let below, let changed):
                (listing.after, .added(above: above, below: below, changed: changed))
            }
        return ListingTable.Rows(
            generation: listing.generation, count: rows.count, change: change, id: { rows[$0].id },
            index: { listing.index(of: $0) }, cell: { index, column in cell(rows[index], column, today: today) },
            label: { index in label(of: rows[index], today: today) })
    }

    private static func cell(_ row: ActivityRow, _ column: String, today: Date) -> ListingTable.Cell {
        switch ActivitySort.Key(rawValue: column) {
        case .time: .text(ActivityWords.time(row.time, today: today))
        case .machine: .text(ActivityWords.machine(row.machine))
        case .from: .text(row.from)
        case .action: .text(row.action)
        case .outcome:
            if let outcome = row.outcome {
                .symbol(outcome.symbolName, text: outcome.title, isProblem: row.isProblem)
            } else {
                .text("")
            }
        case nil: .text("")
        }
    }

    // VoiceOver reads a row as one line.
    private static func label(of row: ActivityRow, today: Date) -> String {
        [
            ActivityWords.time(row.time, today: today), ActivityWords.machine(row.machine), row.from, row.action,
            row.outcome?.title ?? "",
        ]
        .filter { !$0.isEmpty }.joined(separator: ", ")
    }

    // The trail's own lines, as the inspector's Copy Records gives them.
    static func copied(_ row: ActivityRow) -> String {
        row.lines.joined(separator: "\n") + "\n"
    }

    static func copy(_ row: ActivityRow) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(copied(row), forType: .string)
    }

    private func menu(for row: ActivityRow) -> [[ListingTable.MenuItem]] {
        var showing: [ListingTable.MenuItem] = []
        if let session = row.actor?.session {
            showing.append(
                ListingTable.MenuItem(String(localized: "Show This Session", bundle: .module)) { showSession(session) })
        }
        if let machine = row.machine {
            showing.append(
                ListingTable.MenuItem(String(localized: "Show This Machine’s Records", bundle: .module)) {
                    showMachine(machine)
                })
        }
        let copy = ListingTable.MenuItem(String(localized: "Copy Records", bundle: .module)) { Self.copy(row) }
        return [[copy], showing].filter { !$0.isEmpty }
    }
}
