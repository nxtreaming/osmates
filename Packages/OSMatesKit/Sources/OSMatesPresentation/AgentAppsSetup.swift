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
    // Unknown while its settings can't be read.
    public enum Installed: Hashable, Sendable {
        case yes, no, unknown
    }

    public enum State: Hashable, Sendable {
        case notConnected
        case connected(AgentProfile)
        // An entry runs another copy of OSMates, or a command OSMates cannot read as a profile.
        case connectedToAnother
        // Its files say different things, each in `files`, as Xcode's two assistants can.
        case mixed
        // Its settings cannot be read, with why.
        case unreadable(String)
    }

    public enum NextStep: Hashable, Sendable {
        case newSession, restart, reloadThenStart
    }

    // One of its settings files, which Show in Finder reveals, and what OSMates' entry there says.
    public struct File: Hashable, Sendable {
        public var url: URL
        // With `~` for the home, as the Connect sheet names it.
        public var path: String
        public var state: State

        public init(url: URL, path: String, state: State = .notConnected) {
            self.url = url
            self.path = path
            self.state = state
        }
    }

    // OSMates' entry in one file: the program it runs, nil when osmates can't read a command from it, and the profile
    // its arguments give.
    public struct Entry: Hashable, Sendable {
        public var program: String?
        public var profile: AgentProfile?

        public init(program: String?, profile: AgentProfile?) {
            self.program = program
            self.profile = profile
        }
    }

    public var id: String
    public var name: String
    public var installed: Installed
    // Its files' state, or mixed when they differ.
    public var state: State
    public var files: [File]
    // Environment variables that can move its files, which an app opened from the Finder does not have.
    public var locatedBy: [String]
    public var nextStep: NextStep
    // The Mac app that is the agent, whose icon its row shows; nil for a command.
    public var application: URL?

    public init(
        id: String, name: String, installed: Installed, files: [File], locatedBy: [String] = [], nextStep: NextStep,
        application: URL? = nil
    ) {
        self.id = id
        self.name = name
        self.installed = installed
        state = Self.state(of: files)
        self.files = files
        self.locatedBy = locatedBy
        self.nextStep = nextStep
        self.application = application
    }

    // What a file's entry says to this app, whose osmates is `osmates`.
    public static func state(of entry: Entry?, osmates: String) -> State {
        guard let entry else { return .notConnected }
        guard entry.program == osmates, let profile = entry.profile else { return .connectedToAnother }
        return .connected(profile)
    }

    static func state(of files: [File]) -> State {
        guard let first = files.first?.state else { return .notConnected }
        return files.allSatisfy { $0.state == first } ? first : .mixed
    }

    public var isConnected: Bool {
        switch state {
        case .connected, .connectedToAnother, .mixed: true
        case .notConnected, .unreadable: false
        }
    }

    // The tools a Change… starts from: the first file's that this app's osmates serves.
    public var profile: AgentProfile? {
        files.lazy.compactMap { file in
            if case .connected(let profile) = file.state { profile } else { nil }
        }.first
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
