import Foundation
import OSMatesDomain

// Kept in the user's defaults by its raw value (ADR-0155).
public enum SidebarItem: Hashable, Sendable {
    case machine(VirtualMachineID)
    case permissions, credentials, activity, recordings
    case remoteMac(RemoteDeviceID)

    // What the window's one search field filters.
    public enum Scope: Hashable, Sendable {
        case machines, permissions, credentials, activity, recordings
    }

    // The Agents section, in the sidebar's order: Credentials after Permissions (ADR-0107 point 1).
    public static let agents: [SidebarItem] = [.permissions, .credentials, .activity, .recordings]

    public var scope: Scope {
        switch self {
        case .machine, .remoteMac: .machines
        case .permissions: .permissions
        case .credentials: .credentials
        case .activity: .activity
        case .recordings: .recordings
        }
    }

    public var machine: VirtualMachineID? {
        if case .machine(let id) = self { id } else { nil }
    }
}

extension SidebarItem: RawRepresentable {
    public init?(rawValue: String) {
        let parts = rawValue.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        switch (parts[0], parts.count) {
        case ("machine", 2):
            guard let id = VirtualMachineID(parts[1]) else { return nil }
            self = .machine(id)
        case ("remote-mac", 2):
            guard let id = RemoteDeviceID(parts[1]) else { return nil }
            self = .remoteMac(id)
        case ("permissions", 1): self = .permissions
        case ("credentials", 1): self = .credentials
        case ("activity", 1): self = .activity
        case ("recordings", 1): self = .recordings
        default: return nil
        }
    }

    public var rawValue: String {
        switch self {
        case .machine(let id): "machine:\(id)"
        case .remoteMac(let id): "remote-mac:\(id)"
        case .permissions: "permissions"
        case .credentials: "credentials"
        case .activity: "activity"
        case .recordings: "recordings"
        }
    }
}

// Templates, Temporary and Not in Library are sections, not capsules on the rows.
public struct LibrarySections: Hashable, Sendable {
    public var machines: [LibraryEntry]
    public var templates: [LibraryEntry]
    public var temporary: [LibraryEntry]
    public var notInLibrary: [LibraryEntry]
    public var agents: [SidebarItem]
    public var waitingQuestions: Int
    public var remoteMacs: [RemoteMacsModel.Mac]

    // `entries` as the search leaves them, in the library's order.
    public init(
        entries: [LibraryEntry], waitingQuestions: Int = 0, remoteMacs: [RemoteMacsModel.Mac] = [],
        agents: [SidebarItem] = SidebarItem.agents
    ) {
        machines = entries.filter { $0.isInLibrary && !$0.isTemporary && !$0.isTemplate }
        templates = entries.filter { $0.isInLibrary && $0.isTemplate }
        temporary = entries.filter { $0.isInLibrary && $0.isTemporary }
        notInLibrary = entries.filter { !$0.isInLibrary }
        self.agents = agents
        self.waitingQuestions = waitingQuestions
        self.remoteMacs = remoteMacs
    }

    public var entries: [LibraryEntry] {
        machines + templates + temporary + notInLibrary
    }
}
