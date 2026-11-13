import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// A paired Mac's machines; a running one opens in a window of its own, with Open, Return or a double-click (ADR-0151
// point 7, ADR-0155, ADR-0174).
public struct RemoteMacDetail: View {
    @Environment(\.libraryHandlers) private var handlers
    private let mac: RemoteMacsModel.Mac
    @State private var selection: Set<RemoteMachine.ID> = []

    public init(mac: RemoteMacsModel.Mac) {
        self.mac = mac
    }

    public var body: some View {
        VStack(spacing: 0) {
            if !mac.reachable {
                ContentUnavailableView {
                    Label(RemoteMacWords.cannotReach(mac.name), systemImage: "exclamationmark.triangle")
                } description: {
                    Text(verbatim: mac.problem ?? RemoteMacWords.noAnswer)
                    if !mac.machines.isEmpty {
                        Text(verbatim: RemoteMacWords.lastSent)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical)
            }
            if mac.reachable || !mac.machines.isEmpty {
                table
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("library.remoteMacDetail")
    }

    private var table: some View {
        Table(machines, selection: $selection) {
            TableColumn(RemoteMacWords.name) { machine in
                Label {
                    Text(verbatim: machine.name)
                } icon: {
                    Image(systemName: RemoteMacWords.symbolName(of: machine.system))
                }
            }
            TableColumn(RemoteMacWords.state) { machine in
                MachineStatusLabel(MachineStatus(MachineCondition(machine)), system: machine.system)
            }
            TableColumn(RemoteMacWords.agent) { machine in
                Text(verbatim: machine.control?.name ?? "")
            }
        }
        .contextMenu(forSelectionType: RemoteMachine.ID.self) { chosen in
            if let machine = openable(chosen) {
                Button(RemoteMacWords.open) { handlers.openRemote(mac.id, machine) }
            }
        } primaryAction: { chosen in
            if let machine = openable(chosen) {
                handlers.openRemote(mac.id, machine)
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    if let machine = openable(selection) { handlers.openRemote(mac.id, machine) }
                } label: {
                    Label(RemoteMacWords.open, systemImage: "macwindow")
                }
                .help(RemoteMacWords.openHelp)
                .disabled(openable(selection) == nil)
                .accessibilityIdentifier("library.remoteMac.open")
            }
        }
        .overlay {
            if mac.reachable, mac.machines.isEmpty {
                ContentUnavailableView(RemoteMacWords.noMachines, systemImage: "macwindow")
            }
        }
        .accessibilityIdentifier("library.remoteMac.machines")
    }

    private var machines: [RemoteMachine] {
        MachineOrder.sorted(mac.machines, name: \.name, id: \.id)
    }

    // One running or paused machine of a Mac that can be reached.
    private func openable(_ chosen: Set<RemoteMachine.ID>) -> RemoteMachine? {
        guard mac.reachable, chosen.count == 1, let machine = mac.machines.first(where: { chosen.contains($0.id) }),
            machine.state == .running || machine.state == .paused
        else { return nil }
        return machine
    }
}

public enum RemoteMacWords {
    public static var name: String { String(localized: "Name", bundle: .module) }
    public static var state: String { String(localized: "State", bundle: .module) }
    public static var agent: String { String(localized: "Agent", bundle: .module) }
    public static var noMachines: String { String(localized: "No Machines", bundle: .module) }
    public static var noAnswer: String { String(localized: "It doesn’t answer on the network.", bundle: .module) }
    public static var lastSent: String { String(localized: "Showing what it last sent.", bundle: .module) }
    public static var open: String { String(localized: "Open", bundle: .module) }
    public static var openHelp: String {
        String(localized: "View and use the machine in a window of this Mac", bundle: .module)
    }

    public static func cannotReach(_ mac: String) -> String {
        String(localized: "Can’t Reach \(mac)", bundle: .module)
    }

    // The sidebar row's second line.
    public static func summary(of mac: RemoteMacsModel.Mac) -> String {
        guard mac.reachable else { return String(localized: "Can’t be reached", bundle: .module) }
        return String(
            localized: "\(mac.machines.count) machines", bundle: .module, comment: "How many machines a paired Mac has")
    }

    public static func symbolName(of system: GuestOperatingSystem?) -> String {
        switch system {
        case .macOS: "desktopcomputer"
        case .windows: "pc"
        case .linux, .freeBSD: "terminal"
        case nil: "questionmark.square.dashed"
        }
    }
}
