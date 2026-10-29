import Foundation
import OSMatesDomain

// A link a machine's window opens in the app: the machine's Snapshots or Settings window (ADR-0079), or the Agents
// window's Activity or Recordings for the machine (ADR-0107). Any app may open the scheme, so a link only opens a
// window, and anything else is dropped. It shares the app's scheme with a question's link (ADR-0077), under a host of
// its own.
public struct AppLink: Hashable, Sendable {
    public enum Destination: Hashable, Sendable {
        case snapshots
        case settings(pane: MachineSettingsPane?)
        case activity
        case recordings
    }

    public static let scheme = ApprovalID.scheme
    static let host = "machine"

    public var machine: VirtualMachineID
    public var destination: Destination

    public init(machine: VirtualMachineID, destination: Destination) {
        self.machine = machine
        self.destination = destination
    }

    public var url: URL {
        var components = URLComponents()
        components.scheme = Self.scheme
        components.host = Self.host
        switch destination {
        case .snapshots:
            components.path = "/\(machine)/snapshots"
        case .settings(let pane):
            components.path = "/\(machine)/settings"
            components.queryItems = pane.map { [URLQueryItem(name: "pane", value: $0.rawValue)] }
        case .activity:
            components.path = "/\(machine)/activity"
        case .recordings:
            components.path = "/\(machine)/recordings"
        }
        guard let url = components.url else { preconditionFailure("An app link is made of known parts.") }
        return url
    }

    // Exactly the links `url` makes, else nil.
    public init?(_ url: URL) {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
            components.scheme?.lowercased() == Self.scheme, components.host == Self.host,
            components.user == nil, components.password == nil, components.port == nil, components.fragment == nil
        else { return nil }
        let parts = components.path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].isEmpty, let machine = VirtualMachineID(String(parts[1])) else { return nil }
        let query = components.queryItems ?? []
        let destination: Destination
        switch parts[2] {
        case "snapshots" where components.query == nil:
            destination = .snapshots
        case "settings" where components.query == nil:
            destination = .settings(pane: nil)
        case "settings":
            guard query.count == 1, query[0].name == "pane",
                let pane = query[0].value.flatMap(MachineSettingsPane.init(rawValue:))
            else { return nil }
            destination = .settings(pane: pane)
        case "activity" where components.query == nil:
            destination = .activity
        case "recordings" where components.query == nil:
            destination = .recordings
        default:
            return nil
        }
        self.init(machine: machine, destination: destination)
    }
}
