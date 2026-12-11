import AppKit

// SwiftUI `Table` stalled reversing its rows (ADR-0107 point 7, ADR-0155 point 10).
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
        // A symbol before its word; a problem's symbol in its own colors.
        case symbol(String, text: String, isProblem: Bool)
        // A checkbox whose label names its row for VoiceOver, shown without it.
        case toggle(isOn: Bool, label: String)
        // Work under way: a spinner before its word.
        case progress(String)

        public var text: String {
            switch self {
            case .text(let text), .symbol(_, let text, _), .progress(let text): text
            case .toggle: ""
            }
        }
    }

    // How rows differ from the ones shown before them.
    public enum Change: Equatable, Sendable {
        // The same rows in the same order; these changed.
        case contents(IndexSet)
        // The same rows in the same order with others above and below them; `changed` indexes all the rows.
        case added(above: Int, below: Int, changed: IndexSet)
    }

    // The rows to show. Their cells are asked for only while on screen.
    public struct Rows {
        public var generation: Int
        public var count: Int
        // How these rows differ from the listing of generation `after`; nil for other rows.
        public var change: (after: Int, Change)?
        public var id: (Int) -> String
        public var index: (String) -> Int?
        public var cell: (Int, _ column: String) -> Cell
        // What VoiceOver reads for the row, and after it.
        public var label: (Int) -> String
        public var value: (Int) -> String?
        // A cell's help tag.
        public var help: (Int, _ column: String) -> String?
        public var isSelectable: (Int) -> Bool

        public init(
            generation: Int, count: Int, change: (after: Int, Change)?, id: @escaping (Int) -> String,
            index: @escaping (String) -> Int?, cell: @escaping (Int, String) -> Cell, label: @escaping (Int) -> String,
            value: @escaping (Int) -> String? = { _ in nil },
            help: @escaping (Int, String) -> String? = { _, _ in nil },
            isSelectable: @escaping (Int) -> Bool = { _ in true }
        ) {
            self.generation = generation
            self.count = count
            self.change = change
            self.id = id
            self.index = index
            self.cell = cell
            self.label = label
            self.value = value
            self.help = help
            self.isSelectable = isSelectable
        }

        @MainActor static let none = Rows(
            generation: -1, count: 0, change: nil, id: { _ in "" }, index: { _ in nil }, cell: { _, _ in .text("") },
            label: { _ in "" })
    }

    public struct MenuItem {
        public var title: String
        public var isEnabled: Bool
        public var perform: @MainActor () -> Void

        public init(_ title: String, isEnabled: Bool = true, perform: @escaping @MainActor () -> Void) {
            self.title = title
            self.isEnabled = isEnabled
            self.perform = perform
        }
    }

    public let scrollView: NSScrollView = ListingScrollView()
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
    // A row's checkbox was clicked, to this value.
    public var toggled: (Int, _ column: String, Bool) -> Void = { _, _, _ in }
    // Return or a double-click on a row.
    public var opened: ((Int) -> Void)?
    // The Delete key or Edit > Delete on the selected row.
    public var deleted: ((Int) -> Void)?
    // The Space bar on the selected row, which Quick Look takes in Finder.
    public var previewed: ((Int) -> Void)?

    public var generation: Int { rows.generation }

    private let columns: [Column]
    private var rows = Rows.none
    private var selection: String?
    // Set while the table changes its own selection or sort, which are not the person's.
    private var adjusting = false
    private static let textCell = NSUserInterfaceItemIdentifier("listing.text")
    private static let symbolCell = NSUserInterfaceItemIdentifier("listing.symbol")
    private static let toggleCell = NSUserInterfaceItemIdentifier("listing.toggle")
    private static let progressCell = NSUserInterfaceItemIdentifier("listing.progress")

    public init(columns: [Column], sortedBy column: String, ascending: Bool, autosaveName: String?) {
        self.columns = columns
        super.init()
        for column in columns {
            let tableColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(column.id))
            tableColumn.title = column.title
            tableColumn.minWidth = column.minimumWidth
            tableColumn.width = column.width
            // Columns share a narrow window's width down to their minimums, so the last stays in view.
            tableColumn.resizingMask = [.autoresizingMask, .userResizingMask]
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
        tableView.target = self
        tableView.doubleAction = #selector(doubleClicked)
        (tableView as? ListingTableView)?.listing = self
        let rowMenu = NSMenu()
        rowMenu.delegate = self
        rowMenu.autoenablesItems = false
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
        switch rows.change {
        case (previous.generation, .contents(let changed))? where rows.count == previous.count:
            reload(changed)
        case (previous.generation, .added(let above, let below, let changed))?
        where rows.count == previous.count + above + below:
            // The rows shown keep their row views, and only the added ones that come on screen are made.
            let anchor = topRow(of: previous)
            resize {
                tableView.insertRows(
                    at: IndexSet(0..<above).union(IndexSet((rows.count - below)..<rows.count)), withAnimation: [])
            }
            reload(changed)
            restoreSelection()
            keep(anchor)
        default:
            replace(previous)
        }
    }

    // The row views the table has, off screen too, and their cells show the new rows: reloadData drops them all with
    // the cells it keeps for reuse. Rows removed at the end keep their cells for reuse, which noteNumberOfRowsChanged
    // does not; a selection they drop is not the person's. Rows added at the end come with their cells.
    private func replace(_ previous: Rows) {
        let anchor = topRow(of: previous)
        let shown = tableView.numberOfRows
        var kept = IndexSet()
        tableView.enumerateAvailableRowViews { _, row in
            if row < rows.count {
                kept.insert(row)
            }
        }
        resize {
            if rows.count < shown {
                tableView.removeRows(at: IndexSet(rows.count..<shown), withAnimation: [])
            } else if rows.count > shown {
                tableView.insertRows(at: IndexSet(shown..<rows.count), withAnimation: [])
            }
            tableView.reloadData(forRowIndexes: kept, columnIndexes: IndexSet(tableView.tableColumns.indices))
        }
        tableView.enumerateAvailableRowViews { rowView, row in
            if kept.contains(row) {
                describe(rowView, row: row)
                rowShown(row)
            }
        }
        restoreSelection()
        keep(anchor)
    }

    // A change of the row count resizes the table through its animator, whose animation would start a display link, a
    // wait on the window server each time. The selection the rows move is not the person's.
    private func resize(_ change: () -> Void) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            context.allowsImplicitAnimation = false
            adjusting = true
            change()
            adjusting = false
        }
    }

    // Every changed row: the table keeps views for rows it prepared off screen too.
    private func reload(_ changed: IndexSet) {
        guard !changed.isEmpty else { return }
        tableView.reloadData(forRowIndexes: changed, columnIndexes: IndexSet(tableView.tableColumns.indices))
        tableView.enumerateAvailableRowViews { rowView, row in
            if changed.contains(row) {
                describe(rowView, row: row)
            }
        }
    }

    private func keep(_ anchor: (id: String, offset: CGFloat)?) {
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

    private func describe(_ rowView: NSTableRowView, row: Int) {
        rowView.setAccessibilityLabel(rows.label(row))
        rowView.setAccessibilityValue(rows.value(row))
    }

    fileprivate func copySelection() {
        guard tableView.selectedRow >= 0, let text = copied(tableView.selectedRow) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    // What a key does on the selected row; false leaves the key to the table.
    fileprivate func handle(_ key: Key) -> Bool {
        let row = tableView.selectedRow
        guard row >= 0, row < rows.count else { return false }
        let action: ((Int) -> Void)? =
            switch key {
            case .open: opened
            case .delete: deleted
            case .preview: previewed
            }
        guard let action else { return false }
        action(row)
        return true
    }

    fileprivate func handles(_ key: Key) -> Bool {
        guard tableView.selectedRow >= 0 else { return false }
        switch key {
        case .open: return opened != nil
        case .delete: return deleted != nil
        case .preview: return previewed != nil
        }
    }

    @objc private func doubleClicked() {
        let row = tableView.clickedRow
        guard row >= 0, row < rows.count, rows.isSelectable(row) else { return }
        opened?(row)
    }

    @objc private func performItem(_ item: NSMenuItem) {
        (item.representedObject as? MenuAction)?.perform()
    }

    @objc private func toggleColumn(_ item: NSMenuItem) {
        guard let column = item.representedObject as? NSTableColumn else { return }
        column.isHidden.toggle()
        tableView.sizeToFit()
    }

    @objc fileprivate func checkboxClicked(_ checkbox: NSButton) {
        let row = tableView.row(for: checkbox)
        let column = tableView.column(for: checkbox)
        guard row >= 0, row < rows.count, column >= 0 else { return }
        toggled(row, tableView.tableColumns[column].identifier.rawValue, checkbox.state == .on)
    }

    private func cellView(_ cell: Cell) -> NSTableCellView {
        switch cell {
        case .text(let text):
            let view = reused(Self.textCell) { Self.makeCell(Self.textCell, symbol: false) }
            Self.set(text, of: view)
            return view
        case .symbol(let symbol, let text, let isProblem):
            let view = reused(Self.symbolCell) { Self.makeCell(Self.symbolCell, symbol: true) }
            Self.set(text, of: view)
            let image = Self.image(symbol, isProblem: isProblem)
            if view.imageView?.image !== image {
                view.imageView?.image = image
                (view as? ListingCellView)?.symbolChanged()
            }
            let tint: NSColor? = isProblem ? nil : .labelColor
            if view.imageView?.contentTintColor != tint {
                view.imageView?.contentTintColor = tint
            }
            return view
        case .toggle(let isOn, let label):
            let view = reused(Self.toggleCell) { self.makeToggleCell() }
            let checkbox = view.subviews.compactMap { $0 as? NSButton }.first
            checkbox?.state = isOn ? .on : .off
            checkbox?.setAccessibilityLabel(label)
            return view
        case .progress(let text):
            let view = reused(Self.progressCell) { Self.makeProgressCell() }
            view.textField?.stringValue = text
            view.subviews.compactMap { $0 as? NSProgressIndicator }.first?.startAnimation(nil)
            return view
        }
    }

    private func reused(_ identifier: NSUserInterfaceItemIdentifier, _ make: () -> NSTableCellView)
        -> NSTableCellView
    {
        tableView.makeView(withIdentifier: identifier, owner: nil) as? NSTableCellView ?? make()
    }

    private static func set(_ text: String, of view: NSTableCellView) {
        if let field = view.textField, field.stringValue != text {
            field.stringValue = text
        }
    }

    // A problem's symbol in the colors it defines, as a Label in .multicolor draws it; its word says it.
    private static func image(_ symbol: String, isProblem: Bool) -> NSImage? {
        let key = SymbolKey(name: symbol, isProblem: isProblem)
        if let image = symbols[key] {
            return image
        }
        let plain = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        let image = isProblem ? plain?.withSymbolConfiguration(.preferringMulticolor()) : plain
        symbols[key] = image
        return image
    }

    private struct SymbolKey: Hashable {
        var name: String
        var isProblem: Bool
    }

    private static var symbols: [SymbolKey: NSImage] = [:]

    private static func makeCell(_ identifier: NSUserInterfaceItemIdentifier, symbol: Bool) -> NSTableCellView {
        let view = ListingCellView()
        view.identifier = identifier
        view.textField = label(in: view)
        if symbol {
            let image = NSImageView()
            image.setAccessibilityElement(false)
            view.addSubview(image)
            view.imageView = image
            view.lead = (image, width: 16, gap: 4)
        }
        return view
    }

    private func makeToggleCell() -> NSTableCellView {
        let view = ListingCellView()
        view.identifier = Self.toggleCell
        let checkbox = NSButton(checkboxWithTitle: "", target: self, action: #selector(checkboxClicked))
        view.addSubview(checkbox)
        view.centered = checkbox
        return view
    }

    private static func makeProgressCell() -> NSTableCellView {
        let view = ListingCellView()
        view.identifier = progressCell
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isIndeterminate = true
        spinner.setAccessibilityElement(false)
        view.addSubview(spinner)
        view.lead = (spinner, width: nil, gap: 6)
        view.textField = label(in: view)
        return view
    }

    private static func label(in view: NSTableCellView) -> NSTextField {
        let text = NSTextField(labelWithString: "")
        text.lineBreakMode = .byTruncatingTail
        view.addSubview(text)
        return text
    }

    fileprivate enum Key {
        case open, delete, preview
    }
}

extension ListingTable: NSTableViewDataSource, NSTableViewDelegate {
    public func numberOfRows(in tableView: NSTableView) -> Int {
        rows.count
    }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let tableColumn else { return nil }
        let column = tableColumn.identifier.rawValue
        let view = cellView(rows.cell(row, column))
        let help = rows.help(row, column)
        if view.toolTip != help {
            view.toolTip = help
        }
        return view
    }

    public func tableView(_ tableView: NSTableView, didAdd rowView: NSTableRowView, forRow row: Int) {
        describe(rowView, row: row)
        rowShown(row)
    }

    public func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        row < rows.count && rows.isSelectable(row)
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
        for item in menuItems(forRow: tableView.clickedRow) {
            menu.addItem(item)
        }
    }

    // The clicked row's, which may not be the selected one; none outside the rows.
    func menuItems(forRow row: Int) -> [NSMenuItem] {
        guard row >= 0, row < rows.count else { return [] }
        var items: [NSMenuItem] = []
        for (index, group) in menu(row).enumerated() {
            if index > 0 {
                items.append(.separator())
            }
            for entry in group {
                let item = NSMenuItem(title: entry.title, action: #selector(performItem), keyEquivalent: "")
                item.target = self
                item.isEnabled = entry.isEnabled
                item.representedObject = MenuAction(entry.perform)
                items.append(item)
            }
        }
        return items
    }
}

private final class MenuAction: NSObject {
    let perform: @MainActor () -> Void

    init(_ perform: @escaping @MainActor () -> Void) {
        self.perform = perform
    }
}

// Laid out by frame where constraints put them, which took 14 of the 32 ms a first screen's 140 cells took: a symbol or
// spinner 2 points in, the text after it to 2 points short of the edge, a checkbox in the middle, centered vertically.
private final class ListingCellView: NSTableCellView {
    var lead: (view: NSView, width: CGFloat?, gap: CGFloat)?
    var centered: NSView?
    // A row's new text moves nothing, so a cell filled again measures nothing.
    private var placed: (size: NSSize, font: NSFont?)?

    func symbolChanged() {
        placed = nil
        needsLayout = true
    }

    override func layout() {
        super.layout()
        guard placed.map({ $0.size != bounds.size || $0.font != textField?.font }) ?? true else { return }
        placed = (bounds.size, textField?.font)
        var x: CGFloat = 2
        if let lead {
            let size = lead.view.intrinsicContentSize
            let width = lead.width ?? size.width
            place(lead.view, x: x, width: width, height: size.height)
            x += width + lead.gap
        }
        if let textField {
            place(textField, x: x, width: max(bounds.width - x - 2, 0), height: textField.intrinsicContentSize.height)
        }
        if let centered {
            let size = centered.intrinsicContentSize
            place(centered, x: (bounds.width - size.width) / 2, width: size.width, height: size.height)
        }
    }

    // `x` from the leading edge, of the view's alignment rectangle.
    private func place(_ view: NSView, x: CGFloat, width: CGFloat, height: CGFloat) {
        guard height > 0 else { return }
        let leading = userInterfaceLayoutDirection == .rightToLeft ? bounds.width - x - width : x
        let alignment = NSRect(x: leading, y: (bounds.height - height) / 2, width: width, height: height)
        view.frame = backingAlignedRect(view.frame(forAlignmentRect: alignment), options: .alignAllEdgesNearest)
    }
}

// AppKit resizes columns with the window only once they fit, so they are fitted to the first width (#187).
private final class ListingScrollView: NSScrollView {
    private var fitted = false

    override func tile() {
        super.tile()
        guard !fitted, contentView.bounds.width > 0, let table = documentView as? NSTableView else { return }
        fitted = true
        table.sizeToFit()
    }
}

// Edit > Copy and Edit > Delete reach the table as the first responder, and so do Return, Delete and Space.
private final class ListingTableView: NSTableView {
    weak var listing: ListingTable?

    @objc func copy(_ sender: Any?) {
        listing?.copySelection()
    }

    @objc func delete(_ sender: Any?) {
        _ = listing?.handle(.delete)
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(copy(_:)) {
            return selectedRow >= 0
        }
        if item.action == #selector(delete(_:)) {
            return listing?.handles(.delete) == true
        }
        return super.validateUserInterfaceItem(item)
    }

    // Without Command, Option or Control: a shortcut with them is a menu's.
    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control])
        if modifiers.isEmpty, let key = Self.key(of: event), listing?.handle(key) == true {
            return
        }
        super.keyDown(with: event)
    }

    private static func key(of event: NSEvent) -> ListingTable.Key? {
        guard let scalar = event.charactersIgnoringModifiers?.unicodeScalars.first else { return nil }
        switch Int(scalar.value) {
        case NSCarriageReturnCharacter, NSEnterCharacter: return .open
        case NSDeleteCharacter, NSBackspaceCharacter, NSDeleteFunctionKey: return .delete
        case 0x20: return .preview
        default: return nil
        }
    }
}
