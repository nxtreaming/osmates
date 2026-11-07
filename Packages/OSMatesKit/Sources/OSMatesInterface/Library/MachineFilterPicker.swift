import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// A choice carries every name the audit trail knows for the machine (ADR-0098, ADR-0155).
public struct MachineFilterPicker: View {
    private let filter: MachineFilter
    @Binding private var selection: MachineFilter.Choice

    public init(_ filter: MachineFilter, selection: Binding<MachineFilter.Choice>) {
        self.filter = filter
        _selection = selection
    }

    public var body: some View {
        Picker(MachineFilterWords.machine, systemImage: "desktopcomputer", selection: $selection) {
            Text(verbatim: MachineFilterWords.allMachines)
                .tag(MachineFilter.Choice.all)
            ForEach(sections, id: \.kind) { section in
                Section {
                    ForEach(section.machines) { machine in
                        Text(verbatim: machine.name)
                            .tag(MachineFilter.Choice.machine(machine))
                    }
                } header: {
                    if let header = MachineFilterWords.header(of: section.kind) {
                        Text(verbatim: header)
                    }
                }
            }
            // A machine the trail no longer lists, or knows only by a name, stays chosen until the person changes it.
            switch selection {
            case .machine(let chosen) where !filter.choices.contains(selection):
                Text(verbatim: chosen.name)
                    .tag(selection)
            case .named(let name):
                Text(verbatim: name)
                    .tag(selection)
            case .all, .machine:
                EmptyView()
            }
        }
        .help(MachineFilterWords.help)
        .accessibilityIdentifier("library.machineFilter")
    }

    private struct Group {
        var kind: MachineFilter.Kind
        var machines: [MachineFilter.Machine]
    }

    private var sections: [Group] {
        let machines = filter.choices.compactMap { choice -> MachineFilter.Machine? in
            if case .machine(let machine) = choice { machine } else { nil }
        }
        let kinds: [MachineFilter.Kind] = [.library, .temporary, .elsewhere, .deleted]
        return kinds.map { kind in Group(kind: kind, machines: machines.filter { $0.kind == kind }) }
            .filter { !$0.machines.isEmpty }
    }
}

public enum MachineFilterWords {
    public static var machine: String { String(localized: "Machine", bundle: .module) }
    public static var allMachines: String { String(localized: "All Machines", bundle: .module) }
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
