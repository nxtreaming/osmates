import Foundation

// A question for the person, by its id in `osmates://approval/<id>` and `https://osmates.com/approval/<id>`.
public struct ApprovalID: Hashable, Sendable, Codable, LosslessStringConvertible {
    public let rawValue: String

    public init() {
        rawValue = "apr-" + UUID().uuidString.lowercased().filter(\.isHexDigit).prefix(12)
    }

    public init?(_ description: String) {
        guard description.hasPrefix("apr-"), description.dropFirst(4).isASCIIHex(count: 12, allowingUppercase: false)
        else { return nil }
        rawValue = description
    }

    public static let scheme = "osmates"
    static let host = "approval"
    // The site whose association file names the app for /approval/ alone (ADR-0077 point 8).
    public static let webHost = "osmates.com"

    // Either link carries the id and nothing else, so it cannot answer the question (ADR-0077 point 7).
    public var url: URL {
        URL(string: "\(Self.scheme)://\(Self.host)/\(rawValue)") ?? URL(filePath: "/")
    }

    public var webURL: URL {
        URL(string: "https://\(Self.webHost)/\(Self.host)/\(rawValue)") ?? url
    }

    public func link(_ form: ApprovalLinkForm) -> URL {
        switch form {
        case .appScheme: url
        case .web: webURL
        }
    }

    // Only osmates://approval/ or https://osmates.com/approval/, then apr- and 12 hexadecimal digits, without a query, a
    // fragment or anything else.
    public init?(url: URL) {
        guard url.user() == nil, url.port == nil, url.query() == nil, url.fragment() == nil else { return nil }
        let prefix: String
        switch (url.scheme, url.host()) {
        case (Self.scheme, Self.host): prefix = "/"
        case ("https", Self.webHost): prefix = "/\(Self.host)/"
        default: return nil
        }
        let path = url.path(percentEncoded: true)
        guard path.hasPrefix(prefix), let id = ApprovalID(String(path.dropFirst(prefix.count))) else { return nil }
        self = id
    }

    public var description: String { rawValue }

    public init(from decoder: any Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        guard let id = ApprovalID(text) else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "\(text) is not a question id.")
            )
        }
        self = id
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

// Scopes a session needs on a target, the others its profile could use, and what the machine's shares put in reach.
public struct GrantQuestion: Codable, Hashable, Sendable {
    public var target: PermissionTarget
    public var machineName: String?
    public var needed: Set<AgentScope>
    public var offered: Set<AgentScope>
    public var shares: [SharedFolder]
    // The machine's account, when it is an administrator.
    public var administrator: String?

    public init(
        target: PermissionTarget, machineName: String?, needed: Set<AgentScope>, offered: Set<AgentScope>,
        shares: [SharedFolder] = [], administrator: String? = nil
    ) {
        self.target = target
        self.machineName = machineName
        self.needed = needed
        self.offered = offered
        self.shares = shares
        self.administrator = administrator
    }
}

public enum ApprovalSubject: Codable, Hashable, Sendable {
    case grant(GrantQuestion)
    case copy(CopyQuestion)
    // A host file a request names, such as installation media.
    case hostFile(path: String, purpose: String)
    case deleteMachine(machine: VirtualMachineID, name: String, snapshots: Int)
    // After End Session or Undo, a client's grants on the machine wait for the person.
    case useAgain(machine: VirtualMachineID, name: String)
    // Each request of an agent that adds forwards of the Mac's ports (ADR-0084).
    case forward(ForwardQuestion)
    // Each destination an agent asks a machine's network access to let out (ADR-0242).
    case egress(EgressQuestion)

    enum GrantCodingKeys: String, CodingKey { case _0 = "question" }
    enum CopyCodingKeys: String, CodingKey { case _0 = "question" }
    enum ForwardCodingKeys: String, CodingKey { case _0 = "question" }
    enum EgressCodingKeys: String, CodingKey { case _0 = "question" }

    public var target: PermissionTarget {
        switch self {
        case .grant(let question): question.target
        case .copy(let question): .machine(question.machine)
        case .hostFile: .newMachines
        case .deleteMachine(let machine, _, _), .useAgain(let machine, _): .machine(machine)
        case .forward(let question): .machine(question.machine)
        case .egress(let question): .machine(question.machine)
        }
    }

    // Answered for one operation only, whatever the person chooses: what the session snapshot cannot undo.
    public var isOneOperation: Bool {
        switch self {
        case .hostFile, .deleteMachine, .forward, .egress: true
        case .grant, .copy, .useAgain: false
        }
    }

    // What it asks, in OSMates' own words. The model names paths, so their control and bidi characters show escaped.
    public var summary: String {
        switch self {
        case .grant(let question):
            let scopes = question.needed.sorted().map(\.rawValue).joined(separator: ", ")
            return question.machineName.map { "use \($0) (\(scopes))" } ?? "make machines"
        case .copy(let question) where question.direction == .toGuest:
            return
                "copy \(GuestText.escaped(question.hostPath)) on this Mac to "
                + "\(question.machineName):\(GuestText.escaped(question.guestPath))"
        case .copy(let question):
            return
                "copy \(question.machineName):\(GuestText.escaped(question.guestPath)) to "
                + "\(GuestText.escaped(question.hostPath)) on this Mac"
        case .hostFile(let path, let purpose):
            return "read \(GuestText.escaped(path)) on this Mac, which \(purpose)"
        case .deleteMachine(_, let name, let snapshots):
            return "delete \(name)"
                + (snapshots == 0 ? "" : " and its \(snapshots) snapshot\(snapshots == 1 ? "" : "s")")
        case .useAgain(_, let name):
            return "use \(name) again after its session ended"
        case .forward(let question):
            return "forward \(question.summary)"
        case .egress(let question):
            return "let \(question.machineName) reach \(question.rule)"
        }
    }

    // The person's name for the machine it is about, which a Web Push message may carry.
    public var machineName: String? {
        switch self {
        case .grant(let question): question.machineName
        case .copy(let question): question.machineName
        case .hostFile: nil
        case .deleteMachine(_, let name, _), .useAgain(_, let name): name
        case .forward(let question): question.machineName
        case .egress(let question): question.machineName
        }
    }

    // What the person grants to let the client do it without asking, which answers this question too (point 4 of
    // ADR-0077); nil where only an answer to each request does, or the client cannot be allowed for 24 hours.
    public func allowAhead(by client: AgentClient) -> AllowAhead? {
        guard client.kind != .guest, client.kind.durations.contains(.day) else { return nil }
        switch self {
        case .grant(let question) where question.target == .newMachines:
            return AllowAhead(client: client.key, target: .newMachines, scopes: question.needed)
        case .grant(let question):
            guard case .machine(let machine) = question.target else { return nil }
            return AllowAhead(
                client: client.key, target: .machine(machine), scopes: question.needed,
                folders: question.shares.map(FolderAllowance.init))
        case .copy(let question):
            guard let folder = question.folder else { return nil }
            return AllowAhead(
                client: client.key, target: .machine(question.machine), scopes: [.hostTransfer],
                folders: [FolderAllowance(path: folder, readOnly: question.direction == .toGuest)])
        case .hostFile, .deleteMachine, .useAgain, .forward, .egress:
            return nil
        }
    }
}

// The grant for 24 hours that lets a client go ahead, as the person makes it with `osmates agents allow` (ADR-0077
// point 8). The client is its key: the program at its path may have changed since it asked. The machine is its
// identifier: an agent may choose a machine's name, so the command it hands the person names nothing it chose
// (ADR-0235).
public struct AllowAhead: Codable, Hashable, Sendable {
    public enum Target: Codable, Hashable, Sendable {
        case machine(VirtualMachineID)
        case newMachines
    }

    public var client: String
    public var target: Target
    public var scopes: Set<AgentScope>
    // Each keeps its share's mode, or its copy's: a folder copies may only leave stays read-only.
    public var folders: [FolderAllowance]

    public init(client: String, target: Target, scopes: Set<AgentScope>, folders: [FolderAllowance] = []) {
        self.client = client
        self.target = target
        self.scopes = scopes
        self.folders = folders
    }

    public var duration: GrantDuration { .day }
}

public enum ApprovalState: String, Codable, Hashable, Sendable, CaseIterable {
    case pending
    case allowed
    case denied
    case expired

    public var isFinal: Bool { self != .pending }
}

public struct ApprovalRequest: Codable, Hashable, Sendable, Identifiable {
    // How long a question waits for the person, and how long a refusal holds without asking again.
    public static let lifetime: TimeInterval = 10 * 60
    public static let refusalHold: TimeInterval = 10 * 60

    public var id: ApprovalID
    // In the order the questions came, for the app's long poll.
    public var sequence: UInt64
    public var client: AgentClient
    // The asking session: `osmates mcp`, the client above `osmates agent`, or a session of osmates-remoted.
    public var session: AgentSessionID
    // How the asking session reaches osmatesd, which the sheet says (ADR-0143).
    public var transport: AgentSession.Transport
    public var subject: ApprovalSubject
    public var createdAt: Date
    public var expiresAt: Date
    public var state: ApprovalState

    public init(
        id: ApprovalID = ApprovalID(), sequence: UInt64, client: AgentClient, session: AgentSessionID,
        transport: AgentSession.Transport = .mcp, subject: ApprovalSubject, createdAt: Date,
        state: ApprovalState = .pending
    ) {
        self.id = id
        self.sequence = sequence
        self.client = client
        self.session = session
        self.transport = transport
        self.subject = subject
        self.createdAt = createdAt
        expiresAt = createdAt.addingTimeInterval(Self.lifetime)
        self.state = state
    }

    // What the person may choose: none for one operation, else what the client's signature allows.
    public var durations: [GrantDuration] {
        subject.isOneOperation ? [] : client.kind.durations
    }

    public func hasExpired(at now: Date) -> Bool {
        state == .pending && now >= expiresAt
    }

    // What Allow answers: a grant of `scopes` for `duration`, a copy once or its folder for `duration`, and the rest
    // for the one operation.
    public func allowing(
        scopes: Set<AgentScope>, duration: GrantDuration?, folder: String? = nil
    ) -> ApprovalAnswer {
        switch subject {
        case .grant: .allow(duration: duration ?? .session, scopes: scopes, shown: sequence)
        case .copy: .allow(duration: folder == nil ? nil : duration ?? .session, folder: folder)
        case .hostFile, .deleteMachine, .useAgain, .forward, .egress: .allow(duration: nil)
        }
    }

    public var ticket: ApprovalTicket {
        ApprovalTicket(
            id: id, summary: subject.summary, expiresAt: expiresAt, allowAhead: subject.allowAhead(by: client))
    }
}

// What the person answered in the sheet.
public enum ApprovalAnswer: Codable, Hashable, Sendable {
    case deny
    // `duration` nil is this operation only. `scopes` are those the person left ticked; `folder` allows the copies in
    // it. `shown` is the question's sequence in the sheet: a question that changed since is not answered.
    case allow(duration: GrantDuration?, scopes: Set<AgentScope> = [], folder: String? = nil, shown: UInt64? = nil)
}

// What an agent's call gets while the person has not answered.
public struct ApprovalTicket: Codable, Hashable, Sendable {
    public var id: ApprovalID
    public var summary: String
    public var expiresAt: Date
    // What lets the client go ahead, for a client nobody answers the link in.
    public var allowAhead: AllowAhead?

    public init(id: ApprovalID, summary: String, expiresAt: Date, allowAhead: AllowAhead? = nil) {
        self.id = id
        self.summary = summary
        self.expiresAt = expiresAt
        self.allowAhead = allowAhead
    }

    public var url: URL { id.url }
}

// The link an agent's client gets for a question. An app whose signature claims osmates.com's links gets the https
// address, which macOS opens in the app and a client opens as any web page; any other build gets its own scheme, which
// some clients won't open (ADR-0077 point 8).
public enum ApprovalLinkForm: Sendable, Hashable {
    case appScheme
    case web

    public static let claim = "applinks:\(ApprovalID.webHost)"

    public init(associatedDomains: [String]) {
        self = associatedDomains.contains(Self.claim) ? .web : .appScheme
    }
}

// The person's answer to a session that waits for it.
public enum ApprovalOutcome: Codable, Hashable, Sendable {
    case pending(ApprovalTicket)
    case allowed
    case denied
    case expired
}

extension ApprovalSubject: EncodedCases {
    public enum EncodedCase: String, CaseIterable, Hashable, Sendable {
        case grant, copy, hostFile, deleteMachine, useAgain, forward, egress
    }

    public var encodedCase: EncodedCase {
        switch self {
        case .grant: .grant
        case .copy: .copy
        case .hostFile: .hostFile
        case .deleteMachine: .deleteMachine
        case .useAgain: .useAgain
        case .forward: .forward
        case .egress: .egress
        }
    }
}

// The reason is the model's words, which the question shows escaped (ADR-0242).
public struct EgressQuestion: Codable, Hashable, Sendable {
    public var machine: VirtualMachineID
    public var machineName: String
    public var rule: EgressRule
    public var reason: String

    public init(machine: VirtualMachineID, machineName: String, rule: EgressRule, reason: String) {
        self.machine = machine
        self.machineName = machineName
        self.rule = rule
        self.reason = reason
    }

    public var shownReason: String {
        GuestText.inlineEscaped(reason.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
