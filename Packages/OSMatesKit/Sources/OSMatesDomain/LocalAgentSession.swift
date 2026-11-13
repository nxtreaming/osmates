import Foundation

// What a local agent's session shows, in ACP's terms (https://agentclientprotocol.com/protocol/v1/prompt-turn.md).
// Every string in it is the agent's, and the agent's model may have been steered by what it read (ADR-0200).
public struct LocalAgentSessionID: Codable, Hashable, Sendable, CustomStringConvertible {
    public let rawValue: String

    public init(_ rawValue: String) {
        self.rawValue = rawValue
    }

    public var description: String { rawValue }
}

// What the agent said of itself and its capabilities in `initialize`; self-reported, so it names nothing it is trusted
// for.
public struct LocalAgentInfo: Hashable, Sendable {
    public var name: String?
    public var version: String?
    public var canLoadSessions: Bool
    public var canResumeSessions: Bool
    public var canListSessions: Bool
    public var canCloseSessions: Bool
    // The names of the sign-in methods it offers, which the person uses in the agent's own way.
    public var signInMethods: [String]

    public init(
        name: String? = nil, version: String? = nil, canLoadSessions: Bool = false, canResumeSessions: Bool = false,
        canListSessions: Bool = false, canCloseSessions: Bool = false, signInMethods: [String] = []
    ) {
        self.name = name
        self.version = version
        self.canLoadSessions = canLoadSessions
        self.canResumeSessions = canResumeSessions
        self.canListSessions = canListSessions
        self.canCloseSessions = canCloseSessions
        self.signInMethods = signInMethods
    }

    public var canReopenSessions: Bool {
        canListSessions && (canLoadSessions || canResumeSessions)
    }
}

public struct LocalAgentSessionSummary: Hashable, Sendable, Identifiable {
    public var id: LocalAgentSessionID
    public var folder: String
    public var title: String?
    public var updated: Date?

    public init(id: LocalAgentSessionID, folder: String, title: String? = nil, updated: Date? = nil) {
        self.id = id
        self.folder = folder
        self.title = title
        self.updated = updated
    }
}

// An MCP server the agent starts for the session over stdio, with no environment of OSMates' own.
public struct LocalAgentServer: Hashable, Sendable {
    public var name: String
    public var command: String
    public var arguments: [String]

    public init(name: String, command: String, arguments: [String]) {
        self.name = name
        self.command = command
        self.arguments = arguments
    }
}

public enum LocalAgentStopReason: Hashable, Sendable {
    case endTurn, maxTokens, maxTurnRequests, refusal, cancelled
    case other(String)

    public init(_ value: String) {
        switch value {
        case "end_turn": self = .endTurn
        case "max_tokens": self = .maxTokens
        case "max_turn_requests": self = .maxTurnRequests
        case "refusal": self = .refusal
        case "cancelled": self = .cancelled
        default: self = .other(value)
        }
    }
}

public struct LocalAgentToolCall: Hashable, Sendable, Identifiable {
    public enum Kind: String, CaseIterable, Hashable, Sendable {
        case read, edit, delete, move, search, execute, think, fetch
        case switchMode = "switch_mode"
        case other
    }

    // `cancelled` is the client's, for calls a cancelled turn left unfinished.
    public enum Status: String, CaseIterable, Hashable, Sendable {
        case pending
        case inProgress = "in_progress"
        case completed, failed, cancelled

        public var isFinished: Bool {
            self == .completed || self == .failed || self == .cancelled
        }
    }

    public enum Content: Hashable, Sendable {
        case text(String)
        case diff(LocalAgentDiff)
        case terminal(id: String)
        case link(name: String, uri: String)
        // A kind of content the panel does not show, by its type.
        case other(String)
    }

    public struct Location: Hashable, Sendable {
        public var path: String
        public var line: Int?

        public init(path: String, line: Int? = nil) {
            self.path = path
            self.line = line
        }
    }

    // A change to a call: only what is set changes.
    public struct Update: Hashable, Sendable {
        public var id: String
        public var title: String?
        public var kind: Kind?
        public var status: Status?
        public var content: [Content]?
        public var locations: [Location]?
        public var input: String?

        public init(
            id: String, title: String? = nil, kind: Kind? = nil, status: Status? = nil, content: [Content]? = nil,
            locations: [Location]? = nil, input: String? = nil
        ) {
            self.id = id
            self.title = title
            self.kind = kind
            self.status = status
            self.content = content
            self.locations = locations
            self.input = input
        }
    }

    public var id: String
    public var title: String
    public var kind: Kind
    public var status: Status
    public var content: [Content]
    public var locations: [Location]
    // The tool's input as JSON text.
    public var input: String?

    public init(
        id: String, title: String, kind: Kind = .other, status: Status = .pending, content: [Content] = [],
        locations: [Location] = [], input: String? = nil
    ) {
        self.id = id
        self.title = title
        self.kind = kind
        self.status = status
        self.content = content
        self.locations = locations
        self.input = input
    }

    public init(_ update: Update) {
        self.init(id: update.id, title: update.title ?? "")
        apply(update)
    }

    public mutating func apply(_ update: Update) {
        if let title = update.title { self.title = title }
        if let kind = update.kind { self.kind = kind }
        if let status = update.status { self.status = status }
        if let content = update.content { self.content = content }
        if let locations = update.locations { self.locations = locations }
        if let input = update.input { self.input = input }
    }
}

// A file change the agent proposes or made, shown read-only.
public struct LocalAgentDiff: Hashable, Sendable {
    public struct Line: Hashable, Sendable {
        public enum Kind: Hashable, Sendable {
            case unchanged, removed, added
            // Unchanged lines left out between changes.
            case skipped(Int)
        }

        public var kind: Kind
        public var text: String
    }

    public static let maximumLines = 5_000
    public static let context = 3

    public var path: String
    // Nil for a new file.
    public var oldText: String?
    public var newText: String

    public init(path: String, oldText: String?, newText: String) {
        self.path = path
        self.oldText = oldText
        self.newText = newText
    }

    // Whether either side was past `maximumLines`, whose rest `lines` leaves out.
    public var isCut: Bool {
        Self.split(oldText).count > Self.maximumLines || Self.split(newText).count > Self.maximumLines
    }

    // The changes with `context` unchanged lines around each.
    public var lines: [Line] {
        let old = Array(Self.split(oldText).prefix(Self.maximumLines))
        let new = Array(Self.split(newText).prefix(Self.maximumLines))
        let difference = new.difference(from: old)
        var removed = Set<Int>()
        var inserted = Set<Int>()
        for change in difference {
            switch change {
            case .remove(let offset, _, _): removed.insert(offset)
            case .insert(let offset, _, _): inserted.insert(offset)
            }
        }
        var all: [Line] = []
        var oldIndex = 0
        var newIndex = 0
        while oldIndex < old.count || newIndex < new.count {
            if oldIndex < old.count, removed.contains(oldIndex) {
                all.append(Line(kind: .removed, text: old[oldIndex]))
                oldIndex += 1
            } else if newIndex < new.count, inserted.contains(newIndex) {
                all.append(Line(kind: .added, text: new[newIndex]))
                newIndex += 1
            } else if oldIndex < old.count, newIndex < new.count {
                all.append(Line(kind: .unchanged, text: new[newIndex]))
                oldIndex += 1
                newIndex += 1
            } else {
                break
            }
        }
        return Self.trimmed(all)
    }

    static func split(_ text: String?) -> [String] {
        guard let text, !text.isEmpty else { return [] }
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if lines.last == "" {
            lines.removeLast()
        }
        return lines
    }

    private static func trimmed(_ lines: [Line]) -> [Line] {
        let changed = lines.indices.filter { lines[$0].kind != .unchanged }
        guard !changed.isEmpty else { return [] }
        var kept = Set<Int>()
        for index in changed {
            kept.formUnion(max(0, index - context)...min(lines.count - 1, index + context))
        }
        var result: [Line] = []
        var skipped = 0
        for index in lines.indices {
            if kept.contains(index) {
                if skipped > 0 {
                    result.append(Line(kind: .skipped(skipped), text: ""))
                    skipped = 0
                }
                result.append(lines[index])
            } else {
                skipped += 1
            }
        }
        if skipped > 0 {
            result.append(Line(kind: .skipped(skipped), text: ""))
        }
        return result
    }
}

public struct LocalAgentPlanEntry: Hashable, Sendable {
    public enum Priority: String, CaseIterable, Hashable, Sendable {
        case high, medium, low
    }

    public enum Status: String, CaseIterable, Hashable, Sendable {
        case pending
        case inProgress = "in_progress"
        case completed
    }

    public var content: String
    public var priority: Priority
    public var status: Status

    public init(content: String, priority: Priority = .medium, status: Status = .pending) {
        self.content = content
        self.priority = priority
        self.status = status
    }
}

// The agent asks the person before one of its own tool calls
// (https://agentclientprotocol.com/protocol/v1/tool-calls.md#requesting-permission).
public struct LocalAgentPermission: Hashable, Sendable, Identifiable {
    public struct Option: Hashable, Sendable, Identifiable {
        public enum Kind: String, CaseIterable, Hashable, Sendable {
            case allowOnce = "allow_once"
            case allowAlways = "allow_always"
            case rejectOnce = "reject_once"
            case rejectAlways = "reject_always"

            public var allows: Bool {
                self == .allowOnce || self == .allowAlways
            }
        }

        public var id: String
        public var name: String
        public var kind: Kind

        public init(id: String, name: String, kind: Kind) {
            self.id = id
            self.name = name
            self.kind = kind
        }
    }

    // The client's own number for the request, never the agent's id.
    public var id: Int
    public var session: LocalAgentSessionID
    public var toolCall: LocalAgentToolCall.Update
    public var options: [Option]

    public init(id: Int, session: LocalAgentSessionID, toolCall: LocalAgentToolCall.Update, options: [Option]) {
        self.id = id
        self.session = session
        self.toolCall = toolCall
        self.options = options
    }

    // What Escape answers: the first option that refuses once, else no option, which answers `cancelled`.
    public var refusal: Option? {
        options.first { $0.kind == .rejectOnce }
    }
}

public enum LocalAgentUpdate: Hashable, Sendable {
    // Chunks of one message share its id, when the agent gives one.
    case userText(String, message: String?)
    case agentText(String, message: String?)
    case thought(String, message: String?)
    case toolCall(LocalAgentToolCall)
    case toolCallUpdate(LocalAgentToolCall.Update)
    // The whole plan, which replaces the one before.
    case plan([LocalAgentPlanEntry])
    case title(String?)
}

public struct LocalAgentExit: Hashable, Sendable {
    public var status: Int32?
    public var signal: Int32?
    // The end of what it wrote to standard error.
    public var errors: String

    public init(status: Int32? = nil, signal: Int32? = nil, errors: String = "") {
        self.status = status
        self.signal = signal
        self.errors = errors
    }
}

public enum LocalAgentEvent: Hashable, Sendable {
    case update(LocalAgentSessionID, LocalAgentUpdate)
    case permission(LocalAgentPermission)
    // The agent took its question back.
    case permissionWithdrawn(Int)
    case exited(LocalAgentExit)
}

public enum LocalAgentFailure: Error, Hashable, Sendable, CustomStringConvertible {
    case cannotStart(program: String, reason: String)
    // The agent speaks only a protocol version this client doesn't.
    case unsupportedProtocol(Int)
    // The agent wants its own sign-in first, which the person does in the agent's way.
    case needsSignIn
    // The agent's own error message.
    case refused(String)
    case quit(LocalAgentExit)
    case unexpectedReply(method: String)
    case noAnswer(method: String)
    // The session runs a turn already.
    case busy
    // The agent does not offer it.
    case unsupported(method: String)

    public var description: String {
        switch self {
        case .cannotStart(let program, let reason): "\(program) did not start: \(reason)"
        case .unsupportedProtocol(let version): "The agent speaks ACP version \(version) only."
        case .needsSignIn: "The agent asks to be signed in first."
        case .refused(let message): "The agent refused: \(message)"
        case .quit(let exit): "The agent quit (\(exit.status.map(String.init) ?? "signal"))."
        case .unexpectedReply(let method): "The agent answered \(method) with something unexpected."
        case .noAnswer(let method): "The agent did not answer \(method)."
        case .busy: "The agent is still working."
        case .unsupported(let method): "The agent does not offer \(method)."
        }
    }
}
