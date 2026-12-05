import OSMatesDomain
import OSMatesPresentation
import SwiftUI

public struct LibrarySidebar: View {
    @Environment(\.libraryHandlers) private var handlers
    @Binding private var selection: SidebarItem?
    private let sections: LibrarySections

    public init(_ sections: LibrarySections, selection: Binding<SidebarItem?>) {
        self.sections = sections
        _selection = selection
    }

    public var body: some View {
        List(selection: $selection) {
            Section(LibraryWords.machines) {
                rows(sections.machines)
            }
            if !sections.templates.isEmpty {
                Section(LibraryWords.templates) {
                    rows(sections.templates)
                }
            }
            if !sections.temporary.isEmpty {
                Section(LibraryWords.temporary) {
                    rows(sections.temporary)
                }
            }
            if !sections.notInLibrary.isEmpty {
                Section(LibraryWords.notInLibrary) {
                    rows(sections.notInLibrary)
                }
            }
            Section(LibraryWords.agents) {
                ForEach(sections.agents, id: \.self) { item in
                    DestinationRow(item: item, waiting: item == .permissions ? sections.waitingQuestions : 0)
                        .tag(item)
                }
            }
            if !sections.remoteMacs.isEmpty {
                Section(LibraryWords.remoteMacs) {
                    ForEach(sections.remoteMacs) { mac in
                        RemoteMacRow(mac: mac)
                            .tag(SidebarItem.remoteMac(mac.id))
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .contextMenu(forSelectionType: SidebarItem.self) { items in
            if let entry = items.first.flatMap(entry(of:)) {
                MachineActionItems(entry, in: .libraryContextMenu)
            } else if items.isEmpty {
                Button(LibraryWords.newMachine) { handlers.newMachine() }
                    .disabled(!handlers.isAvailable)
                Button(LibraryWords.open) { handlers.open() }
                    .disabled(!handlers.isAvailable)
            }
        } primaryAction: { items in
            // Return and a double-click in the row whose name is a field are the field's.
            if handlers.isAvailable, let entry = items.first.flatMap(entry(of:)),
                handlers.renaming?.machine != entry.id
            {
                handlers.primary(entry)
            }
        }
        // "Permissions" with its badge and a throwaway clone's name fit at the narrowest.
        .navigationSplitViewColumnWidth(min: 180, ideal: 220)
        .focusedValue(\.libraryFocusArea, .sidebar)
        .accessibilityIdentifier("library.sidebar")
    }

    private func rows(_ entries: [LibraryEntry]) -> some View {
        ForEach(entries) { entry in
            MachineSidebarRow(entry: entry)
                .tag(SidebarItem.machine(entry.id))
        }
    }

    private func entry(of item: SidebarItem) -> LibraryEntry? {
        guard let id = item.machine else { return nil }
        return sections.entries.first { $0.id == id }
    }
}

public struct MachineSidebarRow: View {
    @Environment(\.libraryHandlers) private var handlers
    let entry: LibraryEntry

    public init(entry: LibraryEntry) {
        self.entry = entry
    }

    public var body: some View {
        if handlers.renaming?.machine == entry.id {
            Label {
                VStack(alignment: .leading, spacing: 1) {
                    // The name keeps its line, which the icon lines up with, under the field that covers it.
                    Text(verbatim: entry.name)
                        .lineLimit(1)
                        .hidden()
                        .padding(.vertical, 3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .overlay(alignment: .leading) { MachineNameField(entry: entry) }
                    status
                }
            } icon: {
                icon
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(identifier)
        } else {
            Label {
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: entry.name)
                        .lineLimit(1)
                    status
                }
            } icon: {
                icon
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: entry.name))
            .accessibilityValue(Text(verbatim: LibraryWords.accessibilityStatus(of: entry)))
            .accessibilityIdentifier(identifier)
        }
    }

    private var status: some View {
        Text(verbatim: LibraryWords.status(of: entry))
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .lineLimit(1)
    }

    private var icon: some View {
        Image(systemName: LibraryWords.symbolName(of: entry))
    }

    // The host name has no spaces and changes only while the machine is shut down (ADR-0235).
    private var identifier: String {
        "machine.\(entry.hostName ?? entry.name)"
    }
}

// The row's name as a field, its text selected, as Notes and Reminders rename in their sidebars: Return renames, Escape
// cancels, a click elsewhere renames. A refused name keeps the field under an alert that says why (ADR-0235).
private struct MachineNameField: View {
    @Environment(\.libraryHandlers) private var handlers
    let entry: LibraryEntry
    @State private var text: String
    @State private var selection: TextSelection?
    @FocusState private var focused: Bool

    init(entry: LibraryEntry) {
        self.entry = entry
        _text = State(initialValue: entry.name)
        _selection = State(initialValue: TextSelection(range: entry.name.startIndex..<entry.name.endIndex))
    }

    var body: some View {
        TextField(text: $text, selection: $selection) {
            Text("Name", bundle: .module)
        }
        .labelsHidden()
        .textFieldStyle(.roundedBorder)
        .focused($focused)
        .onSubmit { handlers.rename(entry, text) }
        .onExitCommand { handlers.cancelRename() }
        .onChange(of: focused) { _, isFocused in
            if !isFocused, refusal == nil, handlers.renaming?.machine == entry.id {
                handlers.rename(entry, text)
            }
        }
        .onChange(of: refusal) { _, refusal in
            if refusal == nil { editAgain() }
        }
        // The sidebar's outline holds the keyboard until the row it redraws has the field.
        .onAppear { DispatchQueue.main.async { editAgain() } }
        .alert(
            Text(verbatim: refusal.map(MachineNameWords.refusalTitle) ?? ""),
            isPresented: Binding(get: { refusal != nil }, set: { if !$0 { handlers.dismissRenameRefusal() } }),
            presenting: refusal
        ) { _ in
            Button(role: .cancel) {
            } label: {
                Text("OK", bundle: .module)
            }
            .keyboardShortcut(.defaultAction)
        } message: { refusal in
            Text(verbatim: MachineNameWords.refusalMessage(refusal))
        }
        .accessibilityIdentifier("library.renameField")
    }

    private var refusal: MachineNameRefusal? {
        handlers.renaming?.refusal
    }

    private func editAgain() {
        selection = TextSelection(range: text.startIndex..<text.endIndex)
        focused = true
    }
}

private struct DestinationRow: View {
    let item: SidebarItem
    let waiting: Int

    var body: some View {
        Label(LibraryWords.title(of: item) ?? "", systemImage: LibraryWords.symbolName(of: item))
            .badge(waiting)
            .accessibilityValue(waiting > 0 ? Text(verbatim: LibraryWords.waiting(waiting)) : Text(verbatim: ""))
            .accessibilityIdentifier("library.sidebar.\(item.rawValue)")
    }
}

private struct RemoteMacRow: View {
    let mac: RemoteMacsModel.Mac

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: mac.name)
                    .lineLimit(1)
                Text(verbatim: RemoteMacWords.summary(of: mac))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        } icon: {
            Image(systemName: LibraryWords.symbolName(of: .remoteMac(mac.id)))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: mac.name))
        .accessibilityValue(Text(verbatim: RemoteMacWords.summary(of: mac)))
        .accessibilityIdentifier("library.remoteMac.\(mac.id)")
    }
}
