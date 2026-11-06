import AppKit
import OSMatesPlatform
import Testing

// The Activity table's NSTableView (ADR-0107 point 7).
@MainActor
@Suite struct ListingTableTests {
    let table = ListingTable(
        columns: [
            ListingTable.Column(id: "name", title: "Name", minimumWidth: 80, width: 200, canHide: false),
            ListingTable.Column(id: "state", title: "State", minimumWidth: 80, width: 200),
        ],
        sortedBy: "name", ascending: true, autosaveName: nil)
    let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 420, height: 300), styleMask: [.borderless], backing: .buffered,
        defer: false)

    init() {
        window.contentView = table.scrollView
    }

    // Rows named by `ids`, whose State reads `state` and whose label reads both.
    func show(_ ids: [String], generation: Int, state: String = "ok", changed: (after: Int, rows: IndexSet)? = nil) {
        table.show(
            ListingTable.Rows(
                generation: generation, count: ids.count, changed: changed, id: { ids[$0] },
                index: { ids.firstIndex(of: $0) },
                cell: { index, column in column == "name" ? .text(ids[index]) : .text(state) },
                label: { "\(ids[$0]), \(state)" }))
        window.layoutIfNeeded()
    }

    func text(row: Int, column: Int) -> String? {
        (table.tableView.view(atColumn: column, row: row, makeIfNecessary: false) as? NSTableCellView)?.textField?
            .stringValue
    }

    @Test func keepsTheSelectedRowByIdentityAsRowsComeAbove() {
        var chosen: [String?] = []
        table.selected = { chosen.append($0) }
        show(["c", "d"], generation: 1)
        table.tableView.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        #expect(chosen == ["d"])
        show(["a", "b", "c", "d"], generation: 2)
        #expect(table.tableView.selectedRow == 3)
        show(["a", "b"], generation: 3)
        #expect(table.tableView.selectedRow == -1)
        show(["d", "a"], generation: 4)
        #expect(table.tableView.selectedRow == 0)
        #expect(chosen == ["d"], "only the person's choice is reported")
    }

    @Test func keepsTheTopRowOnScreenWhileRowsComeAbove() throws {
        let ids = (0..<200).map { "row-\($0)" }
        show(ids, generation: 1)
        let rowHeight = table.tableView.rect(ofRow: 1).minY - table.tableView.rect(ofRow: 0).minY
        table.tableView.scroll(NSPoint(x: 0, y: table.tableView.rect(ofRow: 50).minY + rowHeight / 2))
        let before = table.tableView.visibleRect.minY - table.tableView.rect(ofRow: 50).minY
        show((0..<5).map { "new-\($0)" } + ids, generation: 2)
        let top = table.tableView.rows(in: table.tableView.visibleRect).location
        #expect(top == 55)
        #expect(abs(table.tableView.visibleRect.minY - table.tableView.rect(ofRow: 55).minY - before) < 1)
    }

    @Test func atTheTopTheRowsThatComeShow() {
        show(["b", "c"], generation: 1)
        show(["a", "b", "c"], generation: 2)
        #expect(table.tableView.rows(in: table.tableView.visibleRect).location == 0)
        #expect(text(row: 0, column: 0) == "a")
    }

    // The same rows in the same order: only the changed row on screen is made again.
    @Test func reloadsOnlyTheRowsWhoseContentsChanged() {
        show(["a", "b", "c"], generation: 1)
        let kept = table.tableView.view(atColumn: 1, row: 0, makeIfNecessary: false)
        show(["a", "b", "c"], generation: 2, state: "failed", changed: (after: 1, rows: IndexSet(integer: 2)))
        #expect(text(row: 2, column: 1) == "failed")
        #expect(table.tableView.view(atColumn: 1, row: 0, makeIfNecessary: false) === kept)
        #expect(text(row: 0, column: 1) == "ok")
        // A change against a listing this table never showed reloads it all.
        show(["a", "b", "c"], generation: 4, state: "failed", changed: (after: 3, rows: IndexSet(integer: 2)))
        #expect(text(row: 0, column: 1) == "failed")
    }

    // A row prepared off screen keeps its views, so a content change must reload it too.
    @Test func reloadsAChangedRowPreparedOffScreen() throws {
        let ids = (0..<100).map { "row-\($0)" }
        show(ids, generation: 1)
        let below = NSMaxRange(table.tableView.rows(in: table.tableView.visibleRect)) + 2
        _ = table.tableView.rowView(atRow: below, makeIfNecessary: true)
        try #require(text(row: below, column: 1) == "ok", "the row below is prepared")
        show(ids, generation: 2, state: "failed", changed: (after: 1, rows: IndexSet(integer: below)))
        #expect(text(row: below, column: 1) == "failed")
        #expect(
            table.tableView.rowView(atRow: below, makeIfNecessary: false)?.accessibilityLabel()
                == "row-\(below), failed")
        table.tableView.scrollRowToVisible(below)
        window.layoutIfNeeded()
        #expect(text(row: below, column: 1) == "failed")
    }

    @Test func aListingShownAlreadyChangesNothing() {
        show(["a"], generation: 1)
        show(["a", "b"], generation: 1)
        #expect(table.tableView.numberOfRows == 1)
    }

    @Test func reportsAHeaderClickAndNotTheOwnersSort() {
        var sorts: [String] = []
        table.sorted = { column, ascending in sorts.append("\(column) \(ascending)") }
        table.sort(by: "state", ascending: false)
        #expect(sorts.isEmpty && table.tableView.sortDescriptors.first?.key == "state")
        table.tableView.sortDescriptors = [NSSortDescriptor(key: "name", ascending: false)]
        #expect(sorts == ["name false"])
    }

    @Test func theHeadersMenuHidesOnlyTheColumnsThatMay() throws {
        let menu = try #require(table.tableView.headerView?.menu)
        table.menuNeedsUpdate(menu)
        #expect(menu.items.map(\.title) == ["State"])
        let item = try #require(menu.items.first)
        _ = (item.target as? NSObject)?.perform(try #require(item.action), with: item)
        #expect(table.tableView.tableColumns.first { $0.identifier.rawValue == "state" }?.isHidden == true)
    }

    @Test func eachRowHasItsLabelAndTypeSelectReadsItsCells() {
        show(["alpha", "beta"], generation: 1)
        #expect(table.tableView.rowView(atRow: 1, makeIfNecessary: false)?.accessibilityLabel() == "beta, ok")
        let name = table.tableView.tableColumns[0]
        #expect(table.tableView(table.tableView, typeSelectStringFor: name, row: 0) == "alpha")
    }
}
