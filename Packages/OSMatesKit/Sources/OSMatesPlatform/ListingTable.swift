import AppKit

// Rows known by identity, reloaded without animation, keeping the selected and top rows (ADR-0107 point 7).
@MainActor
public final class ListingTable: NSObject {
    public struct Column: Sendable {
        public var id: String
        public var title: String
        public var minimumWidth: CGFloat
        public var width: CGFloat
        // The first click on its header sorts this way.
        public var ascendingFirst: Bool
        public var canHide: Bool

        public init(
            id: String, title: String, minimumWidth: CGFloat, width: CGFloat, ascendingFirst: Bool = true,
            canHide: Bool = true
        ) {
            self.id = id
            self.title = title
            self.minimumWidth = minimumWidth
            self.width = width
            self.ascendingFirst = ascendingFirst
            self.canHide = canHide
        }
    }

    public enum Cell: Equatable, Sendable {
        case text(String)
        // A symbol before its word, both red for a problem.
        case symbol(String, text: String, isProblem: Bool)

        public var text: String {
            switch self {
            case .text(let text), .symbol(_, let text, _): text
            }
        }
    }

    // The rows to show. Their cells are asked for only while on screen.
    public struct Rows {
        public var generation: Int
        public var count: Int
        // The same rows in the same order as the listing of generation `after`, these changed; nil for any other rows.
        public var changed: (after: Int, rows: IndexSet)?
        public var id: (Int) -> String
        public var index: (String) -> Int?
        public var cell: (Int, _ column: String) -> Cell
        // What VoiceOver reads for the row.
        public var label: (Int) -> String

        public init(
            generation: Int, count: Int, changed: (after: Int, rows: IndexSet)?, id: @escaping (Int) -> String,
            index: @escaping (String) -> Int?, cell: @escaping (Int, String) -> Cell, label: @escaping (Int) -> String
        ) {
            self.generation = generation
            self.count = count
            self.changed = changed
            self.id = id
            self.index = index
            self.cell = cell
            self.label = label
        }

        @MainActor static let none = Rows(
            generation: -1, count: 0, changed: nil, id: { _ in "" }, index: { _ in nil }, cell: { _, _ in .text("") },
            label: { _ in "" })
    }

    public struct MenuItem {
        public var title: String
        public var perform: @MainActor () -> Void

        public init(_ title: String, perform: @escaping @MainActor () -> Void) {
            self.title = title
            self.perform = perform
        }
    }

    public let scrollView = NSScrollView()
    public let tableView: NSTableView = ListingTableView()
    // The person chose a row, or none.
    public var selected: (String?) -> Void = { _ in }
    // The person clicked a column's header.
    public var sorted: (_ column: String, _ ascending: Bool) -> Void = { _, _ in }
    // A row came on screen.
    public var rowShown: (Int) -> Void = { _ in }
    // What Edit > Copy puts on the pasteboard for a row.
    public var copied: (Int) -> String? = { _ in nil }
    // The context menu of a row.
    public var menu: (Int) -> [[MenuItem]] = { _ in [] }

    public var generation: Int { rows.generation }

    private let columns: [Column]
    private var rows = Rows.none
    private var selection: String?
    // Set while the table changes its own selection or sort, which are not the person's.
    private var adjusting = false
    private static let textCell = NSUserInterfaceItemIdentifier("listing.text")
    private static let symbolCell = NSUserInterfaceItemIdentifier("listing.symbol")

    public init(columns: [Column], sortedBy column: String, ascending: Bool, autosaveName: String?) {
        self.columns = columns
        super.init()
        for column in columns {
            let tableColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(column.id))
            tableColumn.title = column.title
            tableColumn.minWidth = column.minimumWidth
            tableColumn.width = column.width
            tableColumn.resizingMask = .userResizingMask
            tableColumn.sortDescriptorPrototype = NSSortDescriptor(key: column.id, ascending: column.ascendingFirst)
            tableView.addTableColumn(tableColumn)
        }
        tableView.style = .inset
        tableView.usesAlternatingRowBackgroundColors = true
        tableView.usesAutomaticRowHeights = false
        tableView.rowSizeStyle = .default
        tableView.allowsMultipleSelection = false
        tableView.allowsColumnReordering = true
        tableView.allowsColumnResizing = true
        tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        tableView.sortDescriptors = [NSSortDescriptor(key: column, ascending: ascending)]
        tableView.dataSource = self
        tableView.delegate = self
        (tableView as? ListingTableView)?.listing = self
        let rowMenu = NSMenu()
        rowMenu.delegate = self
        tableView.menu = rowMenu
        let headerMenu = NSMenu()
        headerMenu.delegate = self
        tableView.headerView?.menu = headerMenu
        if let autosaveName {
            tableView.autosaveName = autosaveName
            tableView.autosaveTableColumns = true
        }
        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
    }

    // A listing already shown changes nothing.
    public func show(_ rows: Rows) {
        guard rows.generation != self.rows.generation else { return }
        let previous = self.rows
        self.rows = rows
        if let changed = rows.changed, changed.after == previous.generation, rows.count == previous.count {
            // Every changed row: the table keeps views for rows it prepared off screen too.
            tableView.reloadData(forRowIndexes: changed.rows, columnIndexes: IndexSet(tableView.tableColumns.indices))
            tableView.enumerateAvailableRowViews { rowView, row in
                if changed.rows.contains(row) {
                    rowView.setAccessibilityLabel(rows.label(row))
                }
            }
            return
        }
        let anchor = topRow(of: previous)
        tableView.reloadData()
        restoreSelection()
        if let anchor, let index = rows.index(anchor.id) {
            tableView.scroll(
                NSPoint(x: tableView.visibleRect.minX, y: tableView.rect(ofRow: index).minY + anchor.offset))
        }
    }

    // The owner's selection, which follows the person's and stays on its row while rows come and go.
    public func select(_ id: String?) {
        guard id != selection else { return }
        selection = id
        restoreSelection()
    }

    public func sort(by column: String, ascending: Bool) {
        guard tableView.sortDescriptors.first.map({ $0.key != column || $0.ascending != ascending }) ?? true else {
            return
        }
        adjusting = true
        tableView.sortDescriptors = [NSSortDescriptor(key: column, ascending: ascending)]
        adjusting = false
    }

    // Nil at the top, which stays there to show rows that come above.
    private func topRow(of previous: Rows) -> (id: String, offset: CGFloat)? {
        let visible = tableView.visibleRect
        let range = tableView.rows(in: visible)
        guard previous.count > 0, range.location != NSNotFound, range.length > 0, range.location < previous.count,
            visible.minY > tableView.rect(ofRow: 0).minY
        else { return nil }
        return (previous.id(range.location), visible.minY - tableView.rect(ofRow: range.location).minY)
    }

    private func restoreSelection() {
        adjusting = true
        if let selection, let index = rows.index(selection) {
            tableView.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        } else {
            tableView.deselectAll(nil)
        }
        adjusting = false
    }

    fileprivate func copySelection() {
        guard tableView.selectedRow >= 0, let text = copied(tableView.selectedRow) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @objc private func performItem(_ item: NSMenuItem) {
        (item.representedObject as? MenuAction)?.perform()
    }

    @objc private func toggleColumn(_ item: NSMenuItem) {
        guard let column = item.representedObject as? NSTableColumn else { return }
        column.isHidden.toggle()
    }

    private func cellView(_ cell: Cell) -> NSTableCellView {
        switch cell {
        case .text(let text):
            let view =
                tableView.makeView(withIdentifier: Self.textCell, owner: nil) as? NSTableCellView
                ?? Self.makeCell(
                    Self.textCell, symbol: false)
            view.textField?.stringValue = text
            view.textField?.textColor = .labelColor
            return view
        case .symbol(let symbol, let text, let isProblem):
            let view =
                tableView.makeView(withIdentifier: Self.symbolCell, owner: nil) as? NSTableCellView
                ?? Self.makeCell(
                    Self.symbolCell, symbol: true)
            view.textField?.stringValue = text
            view.textField?.textColor = isProblem ? .systemRed : .labelColor
            view.imageView?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            view.imageView?.contentTintColor = isProblem ? .systemRed : .labelColor
            return view
        }
    }

    private static func makeCell(_ identifier: NSUserInterfaceItemIdentifier, symbol: Bool) -> NSTableCellView {
        let view = NSTableCellView()
        view.identifier = identifier
        let text = NSTextField(labelWithString: "")
        text.lineBreakMode = .byTruncatingTail
        text.translatesAutoresizingMaskIntoConstraints = false
        text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.addSubview(text)
        view.textField = text
        var constraints = [
            text.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -2),
            text.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ]
        if symbol {
            let image = NSImageView()
            image.translatesAutoresizingMaskIntoConstraints = false
            image.setAccessibilityElement(false)
            view.addSubview(image)
            view.imageView = image
            constraints += [
                image.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 2),
                image.centerYAnchor.constraint(equalTo: view.centerYAnchor),
                image.widthAnchor.constraint(equalToConstant: 16),
                text.leadingAnchor.constraint(equalTo: image.trailingAnchor, constant: 4),
            ]
        } else {
            constraints.append(text.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 2))
        }
        NSLayoutConstraint.activate(constraints)
        return view
    }
}

extension ListingTable: NSTableViewDataSource, NSTableViewDelegate {
    public func numberOfRows(in tableView: NSTableView) -> Int {
        rows.count
    }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let tableColumn else { return nil }
        return cellView(rows.cell(row, tableColumn.identifier.rawValue))
    }

    public func tableView(_ tableView: NSTableView, didAdd rowView: NSTableRowView, forRow row: Int) {
        rowView.setAccessibilityLabel(rows.label(row))
        rowShown(row)
    }

    public func tableView(_ tableView: NSTableView, typeSelectStringFor tableColumn: NSTableColumn?, row: Int)
        -> String?
    {
        rows.cell(row, (tableColumn ?? tableView.tableColumns.first)?.identifier.rawValue ?? "").text
    }

    public func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        guard !adjusting, let first = tableView.sortDescriptors.first, let key = first.key else { return }
        sorted(key, first.ascending)
    }

    public func tableViewSelectionDidChange(_ notification: Notification) {
        guard !adjusting else { return }
        let row = tableView.selectedRow
        selection = row >= 0 && row < rows.count ? rows.id(row) : nil
        selected(selection)
    }
}

extension ListingTable: NSMenuDelegate {
    public func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        if menu === tableView.headerView?.menu {
            for column in tableView.tableColumns {
                guard columns.first(where: { $0.id == column.identifier.rawValue })?.canHide == true else { continue }
                let item = NSMenuItem(title: column.title, action: #selector(toggleColumn), keyEquivalent: "")
                item.target = self
                item.state = column.isHidden ? .off : .on
                item.representedObject = column
                menu.addItem(item)
            }
            return
        }
        let row = tableView.clickedRow
        guard row >= 0, row < rows.count else { return }
        for (index, group) in self.menu(row).enumerated() {
            if index > 0 {
                menu.addItem(.separator())
            }
            for entry in group {
                let item = NSMenuItem(title: entry.title, action: #selector(performItem), keyEquivalent: "")
                item.target = self
                item.representedObject = MenuAction(entry.perform)
                menu.addItem(item)
            }
        }
    }
}

private final class MenuAction: NSObject {
    let perform: @MainActor () -> Void

    init(_ perform: @escaping @MainActor () -> Void) {
        self.perform = perform
    }
}

// Edit > Copy reaches the table as the first responder.
private final class ListingTableView: NSTableView {
    weak var listing: ListingTable?

    @objc func copy(_ sender: Any?) {
        listing?.copySelection()
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(copy(_:)) {
            return selectedRow >= 0
        }
        return super.validateUserInterfaceItem(item)
    }
}
