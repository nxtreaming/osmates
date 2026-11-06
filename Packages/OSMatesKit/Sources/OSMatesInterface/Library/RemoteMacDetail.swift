import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// Read only until Remote gives these rows actions (ADR-0151 point 7, ADR-0155).
public struct RemoteMacDetail: View {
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
}

public enum RemoteMacWords {
    public static var name: String { String(localized: "Name", bundle: .module) }
    public static var state: String { String(localized: "State", bundle: .module) }
    public static var agent: String { String(localized: "Agent", bundle: .module) }
    public static var noMachines: String { String(localized: "No Machines", bundle: .module) }
    public static var noAnswer: String { String(localized: "It doesn’t answer on the network.", bundle: .module) }
    public static var lastSent: String { String(localized: "Showing what it last sent.", bundle: .module) }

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
        case .linux: "terminal"
        case nil: "questionmark.square.dashed"
        }
    }
}
