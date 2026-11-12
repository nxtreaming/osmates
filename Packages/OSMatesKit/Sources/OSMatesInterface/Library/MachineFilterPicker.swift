import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// A choice carries every name the audit trail knows for the machine (ADR-0098, ADR-0155). With `other`, the menu ends
// with Other Machine…, which chooses nothing itself.
public struct MachineFilterPicker: View {
    private let filter: MachineFilter
    @Binding private var selection: MachineFilter.Choice
    private let other: (() -> Void)?

    private enum Item: Hashable {
        case choice(MachineFilter.Choice)
        case other
    }

    public init(
        _ filter: MachineFilter, selection: Binding<MachineFilter.Choice>, other: (() -> Void)? = nil
    ) {
        self.filter = filter
        _selection = selection
        self.other = other
    }

    public var body: some View {
        Picker(MachineFilterWords.machine, systemImage: "desktopcomputer", selection: item) {
            Text(verbatim: MachineFilterWords.allMachines)
                .tag(Item.choice(.all))
            ForEach(filter.sections, id: \.kind) { section in
                Section {
                    ForEach(section.machines) { machine in
                        Text(verbatim: machine.name)
                            .tag(Item.choice(.machine(machine)))
                    }
                } header: {
                    if let header = MachineFilterWords.header(of: section.kind) {
                        Text(verbatim: header)
                    }
                }
            }
            // A machine the picker does not list, or one known only by a name, stays chosen until the person changes it.
            switch selection {
            case .machine(let chosen) where !filter.lists(chosen.id):
                Text(verbatim: chosen.name)
                    .tag(Item.choice(selection))
            case .named(let name):
                Text(verbatim: name)
                    .tag(Item.choice(selection))
            case .all, .machine:
                EmptyView()
            }
            if other != nil {
                Divider()
                Text(verbatim: MachineFilterWords.otherMachine)
                    .tag(Item.other)
            }
        }
        .help(MachineFilterWords.help)
        .accessibilityIdentifier("library.machineFilter")
    }

    // Other Machine… leaves the selection as it was.
    private var item: Binding<Item> {
        Binding {
            .choice(selection)
        } set: { item in
            switch item {
            case .choice(let choice): selection = choice
            case .other: other?()
            }
        }
    }
}

public enum MachineFilterWords {
    public static var machine: String { String(localized: "Machine", bundle: .module) }
    public static var allMachines: String { String(localized: "All Machines", bundle: .module) }
    public static var otherMachine: String { String(localized: "Other Machine…", bundle: .module) }
    public static var help: String { String(localized: "Show one machine’s records", bundle: .module) }

    public static func header(of kind: MachineFilter.Kind) -> String? {
        switch kind {
        case .library: nil
        case .temporary: LibraryWords.temporary
        case .elsewhere: LibraryWords.notInLibrary
        case .deleted: String(localized: "Deleted", bundle: .module)
        }
    }
}
