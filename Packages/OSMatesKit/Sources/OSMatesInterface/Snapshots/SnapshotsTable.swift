import AppKit
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// FX-135's table: a SwiftUI Table stalled up to 745 ms on a sort that reversed 200 rows (probe P3).
struct SnapshotsTable: NSViewRepresentable {
    struct Actions {
        var revert: @MainActor (SnapshotDetails) -> Void
        var rename: @MainActor (SnapshotDetails) -> Void
        var keep: @MainActor (SnapshotDetails, Bool) -> Void
        var preview: @MainActor (SnapshotDetails) -> Void
        var delete: @MainActor (SnapshotDetails) -> Void
    }

    nonisolated static let pendingRow = "pending"

    let model: SnapshotsModel
    // What the table shows, read where SwiftUI follows them, so a change updates it.
    let generation: Int
    let selection: UUID?
    let sort: SnapshotSort
    let canRevert: Bool
    let actions: Actions

    static let columns = [
        // With their spacing, the minimums fit the library's narrowest detail, 460 points, Keep last (#187).
        column(.name, minimumWidth: 70, width: 220, canHide: false),
        column(.created, minimumWidth: 72, width: 170, ascendingFirst: false),
        column(.contents, minimumWidth: 56, width: 170),
        column(.origin, minimumWidth: 56, width: 130),
        column(.size, minimumWidth: 44, width: 80, ascendingFirst: false),
        column(.kept, minimumWidth: 30, width: 44, ascendingFirst: false, canHide: false),
    ]

    private static func column(
        _ key: SnapshotSort.Key, minimumWidth: CGFloat, width: CGFloat, ascendingFirst: Bool = true,
        canHide: Bool = true
    ) -> ListingTable.Column {
        ListingTable.Column(
            id: key.rawValue, title: SnapshotWords.column(key), minimumWidth: minimumWidth, width: width,
            ascendingFirst: ascendingFirst, canHide: canHide)
    }

    func makeCoordinator() -> ListingTable {
        let table = ListingTable(
            columns: Self.columns, sortedBy: model.sort.key.rawValue, ascending: model.sort.ascending,
            autosaveName: "snapshots.table")
        table.tableView.setAccessibilityLabel(String(localized: "Snapshots", bundle: .module))
        table.tableView.setAccessibilityIdentifier("snapshots.list")
        return table
    }

    func makeNSView(context: Context) -> NSScrollView {
        context.coordinator.scrollView
    }

    func updateNSView(_ view: NSScrollView, context: Context) {
        let table = context.coordinator
        let listing = Listing(model: model)
        table.selected = { id in
            let chosen = id.flatMap(UUID.init(uuidString:))
            if model.selection != chosen {
                model.selection = chosen
            }
        }
        table.sorted = { column, ascending in
            if let key = SnapshotSort.Key(rawValue: column) {
                model.sort = SnapshotSort(key, ascending: ascending)
            }
        }
        table.menu = { index in listing.snapshot(at: index).map(menu) ?? [] }
        table.toggled = { index, _, isOn in
            if let details = listing.snapshot(at: index) { actions.keep(details, isOn) }
        }
        table.opened = { index in listing.snapshot(at: index).map(actions.rename) }
        table.deleted = { index in listing.snapshot(at: index).map(actions.delete) }
        table.previewed = { index in listing.snapshot(at: index).map(actions.preview) }
        table.copied = { index in listing.snapshot(at: index)?.record.name }
        table.sort(by: sort.key.rawValue, ascending: sort.ascending)
        table.show(listing.rows)
        table.select(selection?.uuidString)
    }

    private func menu(for details: SnapshotDetails) -> [[ListingTable.MenuItem]] {
        let record = details.record
        return [
            [
                ListingTable.MenuItem(String(localized: "Revert…", bundle: .module), isEnabled: canRevert) {
                    actions.revert(details)
                }
            ],
            [
                ListingTable.MenuItem(String(localized: "Rename…", bundle: .module)) { actions.rename(details) },
                ListingTable.MenuItem(
                    record.isKept
                        ? String(localized: "Don’t Keep", bundle: .module) : String(localized: "Keep", bundle: .module)
                ) { actions.keep(details, !record.isKept) },
                ListingTable.MenuItem(String(localized: "Quick Look", bundle: .module), isEnabled: details.hasScreen) {
                    actions.preview(details)
                },
            ],
            [ListingTable.MenuItem(String(localized: "Delete…", bundle: .module)) { actions.delete(details) }],
        ]
    }

    // The rows of one generation: the snapshot being taken, then the model's in the person's order.
    struct Listing {
        let pending: SnapshotsModel.PendingSnapshot?
        let snapshots: [SnapshotDetails]
        let generation: Int

        @MainActor
        init(model: SnapshotsModel) {
            pending = model.pending
            snapshots = model.rows
            generation = model.generation
        }

        var offset: Int { pending == nil ? 0 : 1 }

        func snapshot(at index: Int) -> SnapshotDetails? {
            let position = index - offset
            return snapshots.indices.contains(position) ? snapshots[position] : nil
        }

        var rows: ListingTable.Rows {
            let snapshots = snapshots
            let offset = offset
            let pending = pending
            return ListingTable.Rows(
                generation: generation, count: snapshots.count + offset, changed: nil,
                id: { index in
                    index < offset ? SnapshotsTable.pendingRow : snapshots[index - offset].id.uuidString
                },
                index: { id in
                    if id == SnapshotsTable.pendingRow { return pending == nil ? nil : 0 }
                    return snapshots.firstIndex { $0.id.uuidString == id }.map { $0 + offset }
                },
                cell: { index, column in
                    let key = SnapshotSort.Key(rawValue: column)
                    if index < offset, let pending { return Self.cell(pending, key) }
                    return Self.cell(snapshots[index - offset], key)
                },
                label: { index in
                    if index < offset, let pending {
                        return [pending.name ?? SnapshotWords.newSnapshot, SnapshotWords.saving].joined(separator: ", ")
                    }
                    return SnapshotWords.label(snapshots[index - offset])
                },
                value: { index in index < offset ? nil : SnapshotWords.value(snapshots[index - offset]) },
                help: { index, column in
                    guard index >= offset else { return nil }
                    return Self.help(snapshots[index - offset], SnapshotSort.Key(rawValue: column))
                },
                isSelectable: { index in index >= offset })
        }

        private static func cell(_ details: SnapshotDetails, _ key: SnapshotSort.Key?) -> ListingTable.Cell {
            let record = details.record
            switch key {
            case .name: return .text(record.name)
            case .created: return .text(SnapshotWords.created(record.createdAt))
            case .contents:
                guard record.isCrashConsistent, !record.includesMemory else {
                    return .text(SnapshotWords.contents(record))
                }
                return .symbol("exclamationmark.triangle", text: SnapshotWords.contents(record), isProblem: false)
            case .origin: return .text(SnapshotWords.origin(record.origin))
            case .size: return .text(SnapshotWords.size(details) ?? "")
            case .kept: return .toggle(isOn: record.isKept, label: SnapshotWords.keep(record))
            case nil: return .text("")
            }
        }

        private static func cell(_ pending: SnapshotsModel.PendingSnapshot, _ key: SnapshotSort.Key?)
            -> ListingTable.Cell
        {
            switch key {
            case .name: .progress(pending.name ?? SnapshotWords.newSnapshot)
            case .created: .text(SnapshotWords.saving)
            case .contents: .text(SnapshotWords.contents(includesMemory: pending.includesMemory))
            case .origin: .text(SnapshotWords.origin(.manual))
            default: .text("")
            }
        }

        private static func help(_ details: SnapshotDetails, _ key: SnapshotSort.Key?) -> String? {
            switch key {
            case .created: Formats.precise(details.record.createdAt)
            case .contents: details.record.isCrashConsistent ? SnapshotWords.caveat : nil
            case .origin: SnapshotWords.originDetail(details.record.origin)
            case .size: SnapshotWords.sizeHelp
            default: nil
            }
        }
    }
}
