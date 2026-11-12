import AppKit
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// Other Machine…: every machine the trail knows, newest made first, read only once this sheet opens, with a search
// field once they are many, which takes the focus, else the list does. Show filters Activity to the machine chosen
// (ADR-0107 point 7).
public struct OtherMachineView: View {
    public static let idealSize = CGSize(width: 640, height: 440)
    public static let minimumSize = CGSize(width: 480, height: 320)

    private let model: ActivityModel
    private let done: @MainActor () -> Void
    @State private var search = ""
    @State private var selection: VirtualMachineID?
    @State private var sort = OtherMachineTable.Sort(key: .created, ascending: false)

    public init(model: ActivityModel, done: @escaping @MainActor () -> Void) {
        self.model = model
        self.done = done
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Show Another Machine’s Records", bundle: .module)
                .font(.headline)
                .padding([.horizontal, .top])
            if case .read(let machines)? = model.otherMachines, machines.count > OtherMachineList.searchedPast {
                OtherMachineSearchField(
                    text: $search, prompt: String(localized: "Search Machines", bundle: .module)
                )
                .padding([.horizontal, .top])
            }
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.top, 8)
            Divider()
            HStack {
                Spacer()
                Button(role: .cancel) {
                    done()
                } label: {
                    Text("Cancel", bundle: .module)
                }
                .keyboardShortcut(.cancelAction)
                Button {
                    show()
                } label: {
                    Text("Show", bundle: .module)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(chosen == nil)
                .accessibilityIdentifier("agents.activity.otherMachines.show")
            }
            .padding()
        }
        .frame(
            minWidth: Self.minimumSize.width, idealWidth: Self.idealSize.width, maxWidth: .infinity,
            minHeight: Self.minimumSize.height, idealHeight: Self.idealSize.height, maxHeight: .infinity
        )
        .onExitCommand(perform: done)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("agents.activity.otherMachines")
        .task { await model.readOtherMachines() }
        .onDisappear { model.endOtherMachines() }
    }

    @ViewBuilder private var content: some View {
        switch model.otherMachines {
        case .reading?, nil:
            ProgressView {
                Text("Reading the trail’s machines…", bundle: .module)
            }
        case .failed(let error)?:
            ContentUnavailableView {
                Label {
                    Text("The Trail’s Machines Can’t Be Read", bundle: .module)
                } icon: {
                    Image(systemName: "exclamationmark.triangle")
                }
            } description: {
                Text(verbatim: Explanation(error).description)
            } actions: {
                Button {
                    Task { await model.readOtherMachines() }
                } label: {
                    Text("Try Again", bundle: .module)
                }
            }
        case .read(let machines)?:
            let rows = OtherMachineList.rows(machines, search: search, sortedBy: sort.key, ascending: sort.ascending)
            OtherMachineTable(
                rows: rows, selection: $selection, sort: $sort,
                takesFocus: machines.count <= OtherMachineList.searchedPast, opened: show
            )
            .overlay {
                if rows.isEmpty, search.isEmpty {
                    ContentUnavailableView {
                        Label {
                            Text("No Machines", bundle: .module)
                        } icon: {
                            Image(systemName: "desktopcomputer")
                        }
                    }
                } else if rows.isEmpty {
                    ContentUnavailableView.search(text: search)
                }
            }
        }
    }

    // A machine the search hides is not chosen.
    private var chosen: AuditedMachine? {
        guard case .read(let machines)? = model.otherMachines, let selection else { return nil }
        return OtherMachineList.rows(machines, search: search, sortedBy: sort.key, ascending: sort.ascending)
            .first { $0.id == selection }
    }

    private func show() {
        guard let chosen else { return }
        model.show(machine: chosen.id, names: Set(chosen.names))
        done()
    }
}

// The machines in an `NSTableView`, as Activity's rows are: a SwiftUI `Table` diffs every row on the main thread.
struct OtherMachineTable: NSViewRepresentable {
    struct Sort: Hashable {
        var key: OtherMachineList.Key
        var ascending: Bool
    }

    let rows: [AuditedMachine]
    @Binding var selection: VirtualMachineID?
    @Binding var sort: Sort
    // Without the search field, the sheet's focus.
    let takesFocus: Bool
    let opened: () -> Void

    final class Coordinator {
        let table: ListingTable
        var shown: [VirtualMachineID] = []
        var generation = 0

        @MainActor
        init(sort: Sort) {
            let columns = [
                ListingTable.Column(
                    id: OtherMachineList.Key.name.rawValue, title: String(localized: "Name", bundle: .module),
                    minimumWidth: 120, width: 220, canHide: false),
                ListingTable.Column(
                    id: OtherMachineList.Key.created.rawValue, title: String(localized: "Created", bundle: .module),
                    minimumWidth: 100, width: 150, ascendingFirst: false),
                ListingTable.Column(
                    id: OtherMachineList.Key.deleted.rawValue, title: String(localized: "Deleted", bundle: .module),
                    minimumWidth: 100, width: 150, ascendingFirst: false),
                ListingTable.Column(
                    id: OtherMachineList.Key.records.rawValue, title: String(localized: "Records", bundle: .module),
                    minimumWidth: 60, width: 80, ascendingFirst: false),
            ]
            table = ListingTable(
                columns: columns, sortedBy: sort.key.rawValue, ascending: sort.ascending, autosaveName: nil)
            table.tableView.setAccessibilityLabel(String(localized: "Machines", bundle: .module))
            table.tableView.setAccessibilityIdentifier("agents.activity.otherMachines.table")
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(sort: sort)
    }

    func makeNSView(context: Context) -> FocusOnAppear {
        let table = context.coordinator.table
        return FocusOnAppear(table.scrollView, focused: takesFocus ? table.tableView : nil)
    }

    func updateNSView(_ view: FocusOnAppear, context: Context) {
        let coordinator = context.coordinator
        let table = coordinator.table
        table.selected = { id in
            let chosen = id.flatMap { VirtualMachineID($0) }
            if selection != chosen {
                selection = chosen
            }
        }
        table.sorted = { column, ascending in
            if let key = OtherMachineList.Key(rawValue: column) {
                sort = Sort(key: key, ascending: ascending)
            }
        }
        table.opened = { _ in opened() }
        table.sort(by: sort.key.rawValue, ascending: sort.ascending)
        let ids = rows.map(\.id)
        if ids != coordinator.shown {
            coordinator.shown = ids
            coordinator.generation += 1
            table.show(Self.rows(of: rows, generation: coordinator.generation))
        }
        table.select(selection?.description)
    }

    private static func rows(of rows: [AuditedMachine], generation: Int) -> ListingTable.Rows {
        var positions: [String: Int] = [:]
        for (index, machine) in rows.enumerated() {
            positions[machine.id.description] = index
        }
        return ListingTable.Rows(
            generation: generation, count: rows.count, changed: nil, id: { rows[$0].id.description },
            index: { positions[$0] }, cell: { index, column in .text(cell(rows[index], column)) },
            label: { index in
                OtherMachineList.Key.allCases.map { cell(rows[index], $0.rawValue) }.filter { !$0.isEmpty }
                    .joined(separator: ", ")
            })
    }

    private static func cell(_ machine: AuditedMachine, _ column: String) -> String {
        switch OtherMachineList.Key(rawValue: column) {
        case .name: machine.names.isEmpty ? machine.id.description : machine.names.joined(separator: ", ")
        case .created: time(machine.created)
        case .deleted: time(machine.deleted)
        case .records: machine.records.formatted()
        case nil: ""
        }
    }

    private static func time(_ time: String?) -> String {
        OtherMachineList.date(time)?.formatted(date: .abbreviated, time: .shortened) ?? ""
    }
}

// SwiftUI's search field belongs to a window's toolbar or sidebar, which a sheet has neither of.
private struct OtherMachineSearchField: NSViewRepresentable {
    @Binding var text: String
    let prompt: String

    @MainActor
    final class Coordinator: NSObject {
        var text: Binding<String>

        init(text: Binding<String>) {
            self.text = text
        }

        @objc func changed(_ field: NSSearchField) {
            text.wrappedValue = field.stringValue
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text)
    }

    func makeNSView(context: Context) -> NSSearchField {
        let field = FocusedSearchField()
        field.placeholderString = prompt
        field.target = context.coordinator
        field.action = #selector(Coordinator.changed(_:))
        field.setAccessibilityIdentifier("agents.activity.otherMachines.search")
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.text = $text
        if field.stringValue != text {
            field.stringValue = text
        }
    }
}

// The search field shows once the list came: it takes the focus as it appears.
private final class FocusedSearchField: NSSearchField {
    private var focused = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard !focused, let window else { return }
        focused = window.makeFirstResponder(self)
    }
}

// Holds `content` and gives `focused` the focus once it is in a window, as the list a sheet shows once its rows came.
final class FocusOnAppear: NSView {
    private weak var focused: NSView?

    init(_ content: NSView, focused: NSView?) {
        self.focused = focused
        super.init(frame: .zero)
        content.frame = bounds
        content.autoresizingMask = [.width, .height]
        addSubview(content)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window, let focused else { return }
        self.focused = nil
        window.makeFirstResponder(focused)
    }
}
