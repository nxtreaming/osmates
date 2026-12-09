import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// A choice carries every name the audit trail knows for the machine (ADR-0098, ADR-0107 point 7, ADR-0155).
public struct MachineFilterPicker: View {
    private let filter: MachineFilter
    @Binding private var selection: MachineFilter.Choice
    private let other: (() -> Void)?

    enum Item: Hashable {
        case choice(MachineFilter.Choice)
        case other
    }

    struct Line: Hashable, Identifiable {
        var title: String
        var item: Item

        var id: Item { item }
    }

    struct Part: Hashable {
        var header: String?
        var lines: [Line]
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
            ForEach(parts, id: \.self) { part in
                Section {
                    ForEach(part.lines) { line in
                        Text(verbatim: line.title)
                            .tag(line.item)
                    }
                } header: {
                    if let header = part.header {
                        Text(verbatim: header)
                    }
                }
            }
        }
        .help(MachineFilterWords.help)
        .accessibilityIdentifier("library.machineFilter")
    }

    // All Machines, the filter's sections, a chosen machine they don't list, then Other Machine… when there is one. The
    // machine not listed, or one known only by a name, stays until the person changes the choice.
    var parts: [Part] {
        var parts = [Part(lines: [Line(title: MachineFilterWords.allMachines, item: .choice(.all))])]
        parts += filter.sections.map { section in
            Part(
                header: MachineFilterWords.header(of: section.kind),
                lines: section.machines.map { Line(title: $0.name, item: .choice(.machine($0))) })
        }
        let unlisted: String? =
            switch selection {
            case .machine(let chosen) where !filter.lists(chosen.id): chosen.name
            case .named(let name): name
            case .all, .machine: nil
            }
        if let unlisted {
            parts.append(Part(lines: [Line(title: unlisted, item: .choice(selection))]))
        }
        if other != nil {
            parts.append(Part(lines: [Line(title: MachineFilterWords.otherMachine, item: .other)]))
        }
        return parts
    }

    // Other Machine… asks for its sheet and leaves the selection as it was.
    var item: Binding<Item> {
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
