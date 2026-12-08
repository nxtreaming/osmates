import Foundation
import OSMatesDomain

// What a machine reaches past its disks, in the General pane (ADR-0243).
extension MachineSettingsWords {
    static let reachShares = String(localized: "Shared Folders", bundle: .module)
    static let reachClipboard = String(localized: "Clipboard", bundle: .module)
    static let reachDragAndDrop = String(localized: "Drag and Drop", bundle: .module)
    static let reachNetwork = String(localized: "Network Access", bundle: .module)
    static let reachCredentials = String(localized: "Credentials", bundle: .module)
    static let reachUSB = String(localized: "USB Devices", bundle: .module)
    static let reachForwards = String(localized: "Port Forwards", bundle: .module)
    static let reachAgents = String(localized: "Agents", bundle: .module)

    static func listed(_ items: [String]) -> String {
        items.isEmpty
            ? String(localized: "None", bundle: .module)
            : items.formatted(.list(type: .and, width: .short))
    }

    static func shares(_ shares: [MachineReach.Share]) -> String {
        listed(
            shares.map { share in
                share.readOnly
                    ? String(localized: "\(share.name) (Read Only)", bundle: .module)
                    : share.name
            })
    }

    static func onOff(_ on: Bool) -> String {
        on ? String(localized: "On", bundle: .module) : String(localized: "Off", bundle: .module)
    }

    static func network(_ network: MachineReach.Network) -> String {
        switch network.mode {
        case .open: String(localized: "Open", bundle: .module)
        case .allowlist:
            String(
                AttributedString(
                    localized: "Allowed Destinations Only, ^[\(network.rules) rule](inflect: true)", bundle: .module
                ).characters)
        case .blocked: String(localized: "Blocked", bundle: .module)
        }
    }

    static func forwards(_ forwards: [PortForward]) -> String {
        listed(
            forwards.map { forward in
                let transport = forward.transport == .udp ? "/udp" : ""
                return "\(forward.hostPort)\(transport) → \(forward.guest.endpoint(forward.guestPort))"
            })
    }

    static func reachFooter(_ reach: MachineReach, machine: String) -> String {
        if reach.reachesNothing {
            return String(
                localized: "“\(machine)” reaches nothing past its disks. Turn each part back on in its pane.",
                bundle: .module)
        }
        return String(
            localized:
                "Isolate turns off the shared folders, clipboard, drag and drop, USB devices and port forwards, and blocks the network or keeps its allowed destinations.",
            bundle: .module)
    }
}
