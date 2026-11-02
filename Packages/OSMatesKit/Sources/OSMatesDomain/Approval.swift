import Foundation

// A question for the person, by its id in `osmates://approval/<id>`.
public struct ApprovalID: Hashable, Sendable, Codable, LosslessStringConvertible {
    public let rawValue: String

    public init() {
        rawValue = "apr-" + UUID().uuidString.lowercased().filter(\.isHexDigit).prefix(12)
    }

    public init?(_ description: String) {
        guard description.hasPrefix("apr-"), description.count == 16,
            description.dropFirst(4).allSatisfy({ $0.isHexDigit && !$0.isUppercase })
        else { return nil }
        rawValue = description
    }

    public static let scheme = "osmates"
    static let host = "approval"

    // The link carries the id and nothing else, so it cannot answer the question (ADR-0077 point 7).
    public var url: URL {
        URL(string: "\(Self.scheme)://\(Self.host)/\(rawValue)") ?? URL(filePath: "/")
    }

    // Only osmates://approval/apr- and 12 hexadecimal digits, without a query, a fragment or anything else.
    public init?(url: URL) {
        guard url.scheme == Self.scheme, url.host() == Self.host, url.user() == nil, url.port == nil,
            url.query() == nil, url.fragment() == nil
        else { return nil }
        let path = url.path(percentEncoded: true)
        guard path.hasPrefix("/"), let id = ApprovalID(String(path.dropFirst())) else { return nil }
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

    public var target: PermissionTarget {
        switch self {
        case .grant(let question): question.target
        case .copy(let question): .machine(question.machine)
        case .hostFile: .newMachines
        case .deleteMachine(let machine, _, _), .useAgain(let machine, _): .machine(machine)
        case .forward(let question): .machine(question.machine)
        }
    }

    // Answered for one operation only, whatever the person chooses: what the session snapshot cannot undo.
    public var isOneOperation: Bool {
        switch self {
        case .hostFile, .deleteMachine, .forward: true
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
        }
    }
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
    // The asking session's process: `osmates mcp`, or the client above `osmates agent`.
    public var session: MachineOwner
    // How the asking session reaches osmatesd, which the sheet says (ADR-0143).
    public var transport: AgentSession.Transport
    public var subject: ApprovalSubject
    public var createdAt: Date
    public var expiresAt: Date
    public var state: ApprovalState

    public init(
        id: ApprovalID = ApprovalID(), sequence: UInt64, client: AgentClient, session: MachineOwner,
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

    public var ticket: ApprovalTicket {
        ApprovalTicket(id: id, summary: subject.summary, expiresAt: expiresAt)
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

    public init(id: ApprovalID, summary: String, expiresAt: Date) {
        self.id = id
        self.summary = summary
        self.expiresAt = expiresAt
    }

    public var url: URL { id.url }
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
        case grant, copy, hostFile, deleteMachine, useAgain, forward
    }

    public var encodedCase: EncodedCase {
        switch self {
        case .grant: .grant
        case .copy: .copy
        case .hostFile: .hostFile
        case .deleteMachine: .deleteMachine
        case .useAgain: .useAgain
        case .forward: .forward
        }
    }
}
