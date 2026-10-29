import Foundation
import OSMatesDomain

// Closures over the clients' registrar, as SSHSetup; osmatesd takes no part (ADR-0107 point 2).
public struct AgentAppsSetup: Sendable {
    public var apps: @Sendable () -> [AgentApp]
    // A nil profile plans the removal of OSMates' entry.
    public var plan: @Sendable (_ id: String, _ profile: AgentProfile?) throws -> AgentAppPlan
    // What registers a client from Terminal with this app's osmates.
    public var terminalCommand: @Sendable (_ id: String, _ profile: AgentProfile) -> String
    // False on a read-only volume, as a disk image the app runs from: an entry there names a path that goes.
    public var canRegister: Bool

    public init(
        apps: @escaping @Sendable () -> [AgentApp],
        plan: @escaping @Sendable (_ id: String, _ profile: AgentProfile?) throws -> AgentAppPlan,
        terminalCommand: @escaping @Sendable (_ id: String, _ profile: AgentProfile) -> String, canRegister: Bool
    ) {
        self.apps = apps
        self.plan = plan
        self.terminalCommand = terminalCommand
        self.canRegister = canRegister
    }

    // A file changed between the plan and its apply, so nothing was written to it.
    public struct ChangedSincePlan: Error, Hashable, Sendable {
        public init() {}
    }
}

// A client `osmates mcp install` knows, and how it is registered here.
public struct AgentApp: Identifiable, Hashable, Sendable {
    public enum State: Hashable, Sendable {
        case notConnected
        case connected(AgentProfile)
        // An entry runs another copy of OSMates, or a command OSMates cannot read as a profile.
        case connectedToAnother
        // Its settings cannot be read, with why.
        case unreadable(String)
    }

    public enum NextStep: Hashable, Sendable {
        case newSession, restart, reloadThenStart
    }

    public var id: String
    public var name: String
    public var isOnMac: Bool
    public var state: State
    // Its settings files, which Show in Finder reveals.
    public var files: [URL]
    // Environment variables that can move its files, which an app opened from the Finder does not have.
    public var locatedBy: [String]
    public var nextStep: NextStep

    public init(
        id: String, name: String, isOnMac: Bool, state: State, files: [URL], locatedBy: [String] = [],
        nextStep: NextStep
    ) {
        self.id = id
        self.name = name
        self.isOnMac = isOnMac
        self.state = state
        self.files = files
        self.locatedBy = locatedBy
        self.nextStep = nextStep
    }

    public var isConnected: Bool {
        switch state {
        case .connected, .connectedToAnother: true
        case .notConnected, .unreadable: false
        }
    }

    public var profile: AgentProfile? {
        if case .connected(let profile) = state { profile } else { nil }
    }
}

// Only OSMates' entry of each file: the rest of a file can hold secrets.
public struct AgentAppPlan: Sendable {
    public struct Line: Hashable, Sendable {
        public enum Kind: Hashable, Sendable {
            case unchanged, removed, added
        }

        public var kind: Kind
        public var text: String

        public init(_ kind: Kind, _ text: String) {
            self.kind = kind
            self.text = text
        }
    }

    public struct Change: Hashable, Sendable {
        public var file: String
        // OSMates' entry, with only the lines that differ removed or added.
        public var lines: [Line]
        public var backup: String?

        public init(file: String, lines: [Line], backup: String?) {
            self.file = file
            self.lines = lines
            self.backup = backup
        }
    }

    public var changes: [Change]
    public var removedFolders: [String]
    // Commands OSMates runs after the files, each its program's path and arguments.
    public var commands: [[String]]
    // The program a plan needs and no folder has, such as `claude`; nothing can be applied then.
    public var missing: String?
    public var apply: @Sendable () async throws -> Void

    public init(
        changes: [Change] = [], removedFolders: [String] = [], commands: [[String]] = [], missing: String? = nil,
        apply: @escaping @Sendable () async throws -> Void = {}
    ) {
        self.changes = changes
        self.removedFolders = removedFolders
        self.commands = commands
        self.missing = missing
        self.apply = apply
    }

    public var isEmpty: Bool {
        changes.isEmpty && removedFolders.isEmpty && commands.isEmpty && missing == nil
    }
}
