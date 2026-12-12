import AppKit
import Testing

@testable import OSMatesInterface

// The Activity and Snapshots tables' NSTableView (ADR-0107 point 7, ADR-0155 point 10).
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
    func show(_ ids: [String], generation: Int, state: String = "ok", change: (after: Int, ListingTable.Change)? = nil)
    {
        table.show(
            ListingTable.Rows(
                generation: generation, count: ids.count, change: change, id: { ids[$0] },
                index: { ids.firstIndex(of: $0) },
                cell: { index, column in column == "name" ? .text(ids[index]) : .text(state) },
                label: { "\(ids[$0]), \(state)" }))
        window.layoutIfNeeded()
    }

    func view(row: Int, column: Int) -> NSView? {
        table.tableView.view(atColumn: column, row: row, makeIfNecessary: false)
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
        show(["a", "b", "c"], generation: 2, state: "failed", change: (after: 1, .contents(IndexSet(integer: 2))))
        #expect(text(row: 2, column: 1) == "failed")
        #expect(table.tableView.view(atColumn: 1, row: 0, makeIfNecessary: false) === kept)
        #expect(text(row: 0, column: 1) == "ok")
        // A change against a listing this table never showed reloads it all.
        show(["a", "b", "c"], generation: 4, state: "failed", change: (after: 3, .contents(IndexSet(integer: 2))))
        #expect(text(row: 0, column: 1) == "failed")
    }

    // A row prepared off screen keeps its views, so a content change must reload it too.
    @Test func reloadsAChangedRowPreparedOffScreen() throws {
        let ids = (0..<100).map { "row-\($0)" }
        show(ids, generation: 1)
        let below = NSMaxRange(table.tableView.rows(in: table.tableView.visibleRect)) + 2
        _ = table.tableView.rowView(atRow: below, makeIfNecessary: true)
        try #require(text(row: below, column: 1) == "ok", "the row below is prepared")
        show(ids, generation: 2, state: "failed", change: (after: 1, .contents(IndexSet(integer: below))))
        #expect(text(row: below, column: 1) == "failed")
        #expect(
            table.tableView.rowView(atRow: below, makeIfNecessary: false)?.accessibilityLabel()
                == "row-\(below), failed")
        table.tableView.scrollRowToVisible(below)
        window.layoutIfNeeded()
        #expect(text(row: below, column: 1) == "failed")
    }

    // Other rows take the views the table has: no row view or cell is made again, and each shows its new row.
    @Test func otherRowsKeepTheViewsOnScreen() throws {
        show((0..<50).map { "a-\($0)" }, generation: 1)
        let cell = try #require(view(row: 0, column: 0))
        let rowView = try #require(table.tableView.rowView(atRow: 0, makeIfNecessary: false))

        show((0..<60).map { "b-\($0)" }, generation: 2, state: "failed")

        #expect(view(row: 0, column: 0) === cell)
        #expect(table.tableView.rowView(atRow: 0, makeIfNecessary: false) === rowView)
        #expect(text(row: 0, column: 0) == "b-0" && text(row: 0, column: 1) == "failed")
        #expect(rowView.accessibilityLabel() == "b-0, failed")
    }

    // Rows that come above and below the shown ones go in at their places: the shown rows keep their row views and
    // cells, and only a changed one is made again.
    @Test func rowsThatComeAboveAndBelowKeepTheShownRowsViews() throws {
        show(["b", "c"], generation: 1)
        let rowView = try #require(table.tableView.rowView(atRow: 0, makeIfNecessary: false))
        let cell = try #require(view(row: 0, column: 1))

        show(
            ["a", "b", "c", "d"], generation: 2, state: "failed",
            change: (after: 1, .added(above: 1, below: 1, changed: IndexSet(integer: 2))))

        #expect(table.tableView.numberOfRows == 4)
        #expect(table.tableView.rowView(atRow: 1, makeIfNecessary: false) === rowView)
        #expect(view(row: 1, column: 1) === cell && text(row: 1, column: 1) == "ok")
        #expect(text(row: 0, column: 0) == "a" && text(row: 3, column: 0) == "d")
        #expect(text(row: 2, column: 1) == "failed")
        #expect(table.tableView.rowView(atRow: 2, makeIfNecessary: false)?.accessibilityLabel() == "c, failed")
    }

    @Test func rowsThatComeAboveKeepTheTopRowOnScreen() {
        let ids = (0..<200).map { "row-\($0)" }
        show(ids, generation: 1)
        let rowHeight = table.tableView.rect(ofRow: 1).minY - table.tableView.rect(ofRow: 0).minY
        table.tableView.scroll(NSPoint(x: 0, y: table.tableView.rect(ofRow: 50).minY + rowHeight / 2))
        let before = table.tableView.visibleRect.minY - table.tableView.rect(ofRow: 50).minY
        show(
            (0..<5).map { "new-\($0)" } + ids, generation: 2,
            change: (after: 1, .added(above: 5, below: 0, changed: [])))
        #expect(table.tableView.rows(in: table.tableView.visibleRect).location == 55)
        #expect(abs(table.tableView.visibleRect.minY - table.tableView.rect(ofRow: 55).minY - before) < 1)
    }

    // Rows added at the end come with their cells: each row a new screen shows is shown once, never made again.
    @Test func eachNewRowIsShownOnce() {
        show(["a"], generation: 1)
        var shown: [Int: Int] = [:]
        table.rowShown = { shown[$0, default: 0] += 1 }

        show((0..<50).map { "b-\($0)" }, generation: 2)

        let onScreen = table.tableView.rows(in: table.tableView.visibleRect)
        #expect(onScreen.length > 1)
        #expect((onScreen.location..<NSMaxRange(onScreen)).allSatisfy { shown[$0] == 1 }, "\(shown)")
    }

    @Test func fewerRowsDropTheViewsPastThem() {
        show((0..<50).map { "a-\($0)" }, generation: 1)

        show(["x", "y"], generation: 2)

        var rows: [Int] = []
        table.tableView.enumerateAvailableRowViews { _, row in rows.append(row) }
        #expect(table.tableView.numberOfRows == 2 && rows.sorted() == [0, 1])
        #expect(text(row: 1, column: 0) == "y")
    }

    // Each row on screen is shown again with other rows, as a row made again would be, so a page loads under it.
    @Test func eachRowOnScreenIsShownAgainWithOtherRows() {
        show((0..<50).map { "a-\($0)" }, generation: 1)
        var shown: Set<Int> = []
        table.rowShown = { shown.insert($0) }

        show((0..<50).map { "b-\($0)" }, generation: 2)

        let onScreen = table.tableView.rows(in: table.tableView.visibleRect)
        #expect(onScreen.length > 0)
        #expect(shown.isSuperset(of: onScreen.location..<NSMaxRange(onScreen)))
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
        _ = (item.target as? NSObject)?.perform(item.action, with: item)
        #expect(table.tableView.tableColumns.first { $0.identifier.rawValue == "state" }?.isHidden == true)
    }

    @Test func eachRowHasItsLabelAndTypeSelectReadsItsCells() {
        show(["alpha", "beta"], generation: 1)
        #expect(table.tableView.rowView(atRow: 1, makeIfNecessary: false)?.accessibilityLabel() == "beta, ok")
        let name = table.tableView.tableColumns[0]
        #expect(table.tableView(table.tableView, typeSelectStringFor: name, row: 0) == "alpha")
    }

    // A problem's symbol draws in the colors it defines and its word in the text color, never red (CONTRIBUTING.md).
    @Test func aProblemsSymbolTakesItsOwnColorsAndNoRed() {
        table.show(
            ListingTable.Rows(
                generation: 1, count: 2, change: nil, id: { "\($0)" }, index: { Int($0) },
                cell: { index, _ in
                    index == 0
                        ? .symbol("xmark.octagon.fill", text: "Failed", isProblem: true)
                        : .symbol("checkmark.circle", text: "OK", isProblem: false)
                },
                label: { "\($0)" }))
        window.layoutIfNeeded()

        let problem = view(row: 0, column: 0) as? NSTableCellView
        let ok = view(row: 1, column: 0) as? NSTableCellView
        #expect(problem?.imageView?.image != nil)
        #expect(problem?.imageView?.contentTintColor == nil)
        #expect(problem?.textField?.textColor == .labelColor)
        #expect(ok?.imageView?.contentTintColor == .labelColor)
    }

    // Drawing again, as while a spinner turns, leaves each cell's views in place: the text 2 points in, after the
    // symbol, or 6 points after a spinner 2 points in, to 2 points short of the edge whatever its string, each centered
    // in the row. On #573's cells the second draw moved the text over the spinner.
    @Test func cellsDrawTheirViewsWhereTheyArePlaced() throws {
        let long = String(repeating: "a long name ", count: 40)
        table.show(
            ListingTable.Rows(
                generation: 1, count: 2, change: nil, id: { "\($0)" }, index: { Int($0) },
                cell: { index, column in
                    switch (index, column) {
                    case (0, "name"): .text("short")
                    case (1, "name"): .progress(long)
                    case (0, _): .symbol("checkmark.circle", text: "OK", isProblem: false)
                    default: .toggle(isOn: true, label: "Keep")
                    }
                },
                label: { "\($0)" }))
        window.layoutIfNeeded()
        window.display()
        let cells = try [(0, 0), (1, 0), (0, 1), (1, 1)].map { try #require(view(row: $0.0, column: $0.1)) }
        let placed = cells.map { $0.subviews.map(\.frame) }

        window.contentView?.needsDisplay = true
        window.display()

        #expect(cells.map { $0.subviews.map(\.frame) } == placed)
        func alignment(_ view: NSView) -> NSRect { view.alignmentRect(forFrame: view.frame) }
        func isCentered(_ view: NSView, in cell: NSView) -> Bool { abs(alignment(view).midY - cell.bounds.midY) <= 0.5 }
        func reachesTheEnd(_ text: NSView, of cell: NSView) -> Bool {
            abs(alignment(text).maxX - (cell.bounds.maxX - 2)) <= 0.5
        }

        let text = try #require((cells[0] as? NSTableCellView)?.textField)
        #expect(abs(alignment(text).minX - 2) <= 0.5)
        #expect(reachesTheEnd(text, of: cells[0]) && isCentered(text, in: cells[0]))

        let progress = try #require((cells[1] as? NSTableCellView)?.textField)
        let spinner = try #require(cells[1].subviews.first { $0 is NSProgressIndicator })
        #expect(abs(alignment(spinner).minX - 2) <= 0.5 && isCentered(spinner, in: cells[1]))
        #expect(abs(alignment(progress).minX - (alignment(spinner).maxX + 6)) <= 0.5)
        #expect(reachesTheEnd(progress, of: cells[1]) && isCentered(progress, in: cells[1]))

        let symbol = try #require(cells[2] as? NSTableCellView)
        let image = try #require(symbol.imageView)
        let symbolText = try #require(symbol.textField)
        #expect(alignment(image).minX >= 2 && alignment(image).maxX < alignment(symbolText).minX)
        #expect(isCentered(image, in: symbol))
        #expect(reachesTheEnd(symbolText, of: symbol) && isCentered(symbolText, in: symbol))

        let checkbox = try #require(cells[3].subviews.first { $0 is NSButton })
        #expect(abs(alignment(checkbox).midX - cells[3].bounds.midX) <= 0.5 && isCentered(checkbox, in: cells[3]))
    }

    // #187's narrow window kept 800 points of columns and hid the last behind the scroller.
    @Test func columnsShareANarrowWidthDownToTheirMinimums() {
        let wide = ListingTable(
            columns: [
                ListingTable.Column(id: "name", title: "Name", minimumWidth: 80, width: 400),
                ListingTable.Column(id: "state", title: "State", minimumWidth: 60, width: 400),
            ],
            sortedBy: "name", ascending: true, autosaveName: nil)
        window.contentView = wide.scrollView
        wide.show(
            ListingTable.Rows(
                generation: 1, count: 1, change: nil, id: { _ in "a" }, index: { _ in 0 },
                cell: { _, _ in .text("a") },
                label: { _ in "a" }))
        window.layoutIfNeeded()

        let columns = wide.tableView.tableColumns
        #expect(columns.allSatisfy { $0.resizingMask.contains(.autoresizingMask) })
        #expect(columns.allSatisfy { $0.width >= $0.minWidth })
        let last = wide.tableView.rect(ofColumn: columns.count - 1)
        #expect(last.maxX <= wide.scrollView.contentView.bounds.maxX + 1, "\(last)")
    }

    // Return and a double-click open a row, Delete and Space go to the owner, and a row that may not be chosen is not.
    @Test func keysGoToTheSelectedRow() throws {
        var heard: [String] = []
        table.opened = { heard.append("open \($0)") }
        table.deleted = { heard.append("delete \($0)") }
        table.previewed = { heard.append("preview \($0)") }
        show(["a", "b"], generation: 1)
        table.tableView.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)

        for key in ["\r", "\u{7F}", " ", "x"] {
            let event = try #require(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, characters: key, charactersIgnoringModifiers: key,
                    isARepeat: false, keyCode: 0))
            table.tableView.keyDown(with: event)
        }

        #expect(heard == ["open 1", "delete 1", "preview 1"])
        #expect(table.tableView.validateUserInterfaceItem(menuItem(#selector(NSText.delete(_:)))))
    }

    @Test func withoutAnOwnerTheKeysAndEditDeleteStayTheTables() {
        show(["a"], generation: 1)
        table.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)

        #expect(!table.tableView.validateUserInterfaceItem(menuItem(#selector(NSText.delete(_:)))))
    }

    @Test func aRowThatMayNotBeChosenIsNot() {
        var chosen: [String?] = []
        table.selected = { chosen.append($0) }
        table.show(
            ListingTable.Rows(
                generation: 1, count: 2, change: nil, id: { ["pending", "a"][$0] },
                index: { ["pending", "a"].firstIndex(of: $0) }, cell: { _, _ in .progress("Saving") },
                label: { _ in "" }, isSelectable: { $0 > 0 }))
        window.layoutIfNeeded()

        #expect(!table.tableView(table.tableView, shouldSelectRow: 0))
        #expect(table.tableView(table.tableView, shouldSelectRow: 1))
    }

    // A checkbox names its row for VoiceOver, and its click says which row and column, and to what.
    @Test func aCheckboxReportsItsRowAndValue() throws {
        var toggles: [String] = []
        table.toggled = { row, column, isOn in toggles.append("\(row) \(column) \(isOn)") }
        let ids = ["a", "b"]
        table.show(
            ListingTable.Rows(
                generation: 1, count: 2, change: nil, id: { ids[$0] }, index: { ids.firstIndex(of: $0) },
                cell: { row, column in
                    column == "state" ? .toggle(isOn: row == 0, label: "Keep \(ids[row])") : .text(ids[row])
                },
                label: { ids[$0] }, value: { $0 == 1 ? "as after a power cut" : nil },
                help: { _, column in column == "name" ? "the name" : nil }))
        window.layoutIfNeeded()

        let checkbox = try #require(view(row: 1, column: 1)?.subviews.compactMap { $0 as? NSButton }.first)
        #expect(checkbox.accessibilityLabel() == "Keep b" && checkbox.state == .off)
        checkbox.performClick(nil)
        #expect(toggles == ["1 state true"])
        #expect(
            table.tableView.rowView(atRow: 1, makeIfNecessary: false)?.accessibilityValue() as? String
                == "as after a power cut")
        #expect(view(row: 0, column: 0)?.toolTip == "the name")
    }

    // An item that is off shows disabled: the menu does not enable it by itself.
    @Test func aMenuItemThatIsOffShowsDisabled() throws {
        table.menu = { _ in
            [[ListingTable.MenuItem("Revert…", isEnabled: false) {}], [ListingTable.MenuItem("Delete…") {}]]
        }
        show(["a"], generation: 1)
        #expect(table.tableView.menu?.autoenablesItems == false)

        let items = table.menuItems(forRow: 0)

        let entries = items.filter { !$0.isSeparatorItem }
        #expect(items.count == 3 && items[1].isSeparatorItem)
        #expect(entries.map(\.title) == ["Revert…", "Delete…"])
        #expect(entries.map(\.isEnabled) == [false, true])
        #expect(table.menuItems(forRow: 1).isEmpty)
    }

    private func menuItem(_ action: Selector) -> NSMenuItem {
        NSMenuItem(title: "", action: action, keyEquivalent: "")
    }
}
