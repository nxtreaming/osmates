import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// Read only until rl18-remote-view (ADR-0151 point 7).
struct RemoteMacsSection: View {
    @Environment(RemoteMacsModel.self) private var remoteMacs

    var body: some View {
        if !remoteMacs.macs.isEmpty {
            Section("Remote Macs") {
                ForEach(remoteMacs.macs) { mac in
                    DisclosureGroup {
                        if mac.machines.isEmpty {
                            Text(mac.reachable ? "No machines" : "Can't be reached")
                                .foregroundStyle(.secondary)
                        }
                        ForEach(mac.machines) { machine in
                            RemoteMachineRow(machine: machine)
                        }
                    } label: {
                        Label {
                            VStack(alignment: .leading) {
                                Text(mac.name)
                                if !mac.reachable {
                                    Text(mac.problem ?? String(localized: "Not reachable"))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                            }
                        } icon: {
                            Image(
                                systemName: mac.reachable
                                    ? "desktopcomputer" : "desktopcomputer.trianglebadge.exclamationmark")
                        }
                    }
                    .selectionDisabled()
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("library.remoteMac.\(mac.id)")
                }
            }
        }
    }
}

private struct RemoteMachineRow: View {
    let machine: RemoteMachine

    var body: some View {
        VStack(alignment: .leading) {
            Text(machine.name)
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .selectionDisabled()
        .accessibilityElement(children: .combine)
    }

    private var detail: String {
        let state = machine.state.rawValue.capitalized
        guard let control = machine.control else { return state }
        return "\(state) · \(control.summary)"
    }
}
