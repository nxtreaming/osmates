import Foundation
import OSMatesDomain

// Any app may open the scheme, so a link only selects or opens, and anything else is dropped (ADR-0079, ADR-0155).
public struct AppLink: Hashable, Sendable {
    public enum Destination: Hashable, Sendable {
        // Machine > Show in Library.
        case library
        case snapshots
        case settings(pane: MachineSettingsPane?)
        case activity
        case recordings
        // The app's Agent window for the machine, which starts nothing by itself (ADR-0200).
        case agent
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
        case .library:
            components.path = "/\(machine)"
        case .snapshots:
            components.path = "/\(machine)/snapshots"
        case .settings(let pane):
            components.path = "/\(machine)/settings"
            components.queryItems = pane.map { [URLQueryItem(name: "pane", value: $0.rawValue)] }
        case .activity:
            components.path = "/\(machine)/activity"
        case .recordings:
            components.path = "/\(machine)/recordings"
        case .agent:
            components.path = "/\(machine)/agent"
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
        guard (2...3).contains(parts.count), parts[0].isEmpty, let machine = VirtualMachineID(String(parts[1])) else {
            return nil
        }
        guard parts.count == 3 else {
            guard components.query == nil else { return nil }
            self.init(machine: machine, destination: .library)
            return
        }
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
        case "agent" where components.query == nil:
            destination = .agent
        default:
            return nil
        }
        self.init(machine: machine, destination: destination)
    }
}
