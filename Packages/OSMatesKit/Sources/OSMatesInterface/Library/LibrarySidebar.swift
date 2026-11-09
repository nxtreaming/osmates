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
            if handlers.isAvailable, let entry = items.first.flatMap(entry(of:)) {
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
    let entry: LibraryEntry

    public init(entry: LibraryEntry) {
        self.entry = entry
    }

    public var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: entry.name)
                    .lineLimit(1)
                Text(verbatim: LibraryWords.status(of: entry))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        } icon: {
            Image(systemName: LibraryWords.symbolName(of: entry))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: entry.name))
        .accessibilityValue(Text(verbatim: LibraryWords.accessibilityStatus(of: entry)))
        .accessibilityIdentifier("machine.\(entry.name)")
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
