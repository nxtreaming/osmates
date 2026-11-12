import Foundation

// One line of osmatesd's audit trail (ADR-0098 point 3).
public struct AuditRecord: Codable, Hashable, Sendable {
    // No record follows a seq past this one: a detail's integer holds every seq up to it, and no trail gets there.
    public static let maximumSeq = UInt64(Int64.max)

    public var seq: UInt64
    // RFC 3339 in UTC with milliseconds.
    public var time: String
    public var type: AuditRecordType
    public var by: AuditActor?
    public var machine: AuditMachine?
    public var tool: AuditToolCall?
    public var op: String?
    public var detail: [String: AuditValue]
    public var outcome: AuditOutcome?
    public var ref: UInt64?
    public var job: JobID?
    public var prev: String

    public init(
        seq: UInt64, time: String, type: AuditRecordType, by: AuditActor? = nil, machine: AuditMachine? = nil,
        tool: AuditToolCall? = nil, op: String? = nil, detail: [String: AuditValue] = [:],
        outcome: AuditOutcome? = nil, ref: UInt64? = nil, job: JobID? = nil, prev: String
    ) {
        self.seq = seq
        self.time = time
        self.type = type
        self.by = by
        self.machine = machine
        self.tool = tool
        self.op = op
        self.detail = detail
        self.outcome = outcome
        self.ref = ref
        self.job = job
        self.prev = prev
    }

    public static func time(_ date: Date) -> String {
        date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    }

    public var date: Date? {
        try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(time)
    }
}

public enum AuditRecordType: String, Codable, Hashable, Sendable, CaseIterable {
    case file, session, call, result, job, event, gap, prune
}

// Who asked: a program of OSMates, osmatesd itself, an agent's session with its client (ADR-0098 point 3), a program
// in a guest by its account there (ADR-0131), or Remote's helper (ADR-0093 point 4).
public struct AuditActor: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Hashable, Sendable, CaseIterable {
        case app, cli, window, osmatesd, agent, guest, remote
        // A paired Mac, by its id, name and fingerprint (ADR-0151 point 11).
        case device
    }

    public var kind: Kind
    // `<pid>@<start seconds>` of `osmates mcp` or of a command.
    public var session: String?
    public var client: String?
    public var clientKind: String?
    public var organization: String?
    // A paired Mac's device certificate.
    public var fingerprint: String?

    public init(
        kind: Kind, session: String? = nil, client: String? = nil, clientKind: String? = nil,
        organization: String? = nil, fingerprint: String? = nil
    ) {
        self.kind = kind
        self.session = session
        self.client = client.map { AuditValue.cut(GuestText.escaped($0)) }
        self.clientKind = clientKind
        self.organization = organization.map { AuditValue.cut(GuestText.escaped($0)) }
        self.fingerprint = fingerprint
    }

    // Its session is the Mac's id, which `audit show --session` finds.
    public init(device: DeviceReference) {
        self.init(kind: .device, session: device.id.rawValue, client: device.name, fingerprint: device.fingerprint.hex)
    }

    public init(agent: AgentSession) {
        self.init(
            kind: .agent, session: agent.id.description, client: agent.client.name,
            clientKind: agent.client.kind.rawValue, organization: agent.client.organization)
    }

    // Never a session, so `audit show --session` never matches a guest's word.
    public init(guest caller: GuestCaller) {
        self.init(kind: .guest, client: caller.account)
    }

    // A command the person typed in Terminal, which is part of macOS, has no client above it.
    public init(commandLine process: MachineOwner, client: AgentClient?) {
        let client = client?.kind == .unidentified ? nil : client
        self.init(
            kind: .cli, session: Self.session(process), client: client?.name, clientKind: client?.kind.rawValue,
            organization: client?.organization)
    }

    public static func session(_ process: MachineOwner) -> String {
        AgentSessionID.process(process).description
    }

    // When a session's process started, from its name.
    public static func sessionStart(_ session: String) -> Date? {
        let parts = session.split(separator: "@")
        guard parts.count == 2, Int32(parts[0]) != nil, let seconds = Int64(parts[1]) else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(seconds))
    }

    public static let osmatesd = AuditActor(kind: .osmatesd)
}

// The app's session in the trail, which osmatesd takes from the app alone (ADR-0180).
public enum AuditOrigin: String, Codable, Hashable, Sendable, CaseIterable {
    // Shortcuts, Spotlight or Siri ran one of the app's App Intents.
    case shortcuts
}

// What a request named: an identifier, a name, or both once osmatesd knows them.
public struct AuditMachine: Codable, Hashable, Sendable {
    public var id: VirtualMachineID?
    public var name: String?

    public init(id: VirtualMachineID? = nil, name: String? = nil) {
        self.id = id
        self.name = name.map { AuditValue.cut(GuestText.escaped($0)) }
    }
}

// The MCP tool or method and the JSON-RPC id `osmates mcp` reported for a request (ADR-0098 point 13).
public struct AuditToolCall: Codable, Hashable, Sendable {
    public static let maximumLength = 64

    public var name: String
    public var call: String

    public init?(name: String, call: String) {
        let nameAllowed = name.unicodeScalars.allSatisfy { scalar in
            scalar.isASCII
                && (scalar.properties.isAlphabetic || ("0"..."9").contains(scalar)
                    || "_/-".unicodeScalars
                        .contains(scalar))
        }
        let callAllowed = call.unicodeScalars.allSatisfy { $0.value >= 0x21 && $0.value <= 0x7E }
        guard (1...Self.maximumLength).contains(name.utf8.count), nameAllowed,
            (1...Self.maximumLength).contains(call.utf8.count), callAllowed
        else { return nil }
        self.name = name
        self.call = call
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let name = try container.decode(String.self, forKey: .name)
        let call = try container.decode(String.self, forKey: .call)
        guard let valid = AuditToolCall(name: name, call: call) else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Not a tool call."))
        }
        self = valid
    }
}

public struct AuditOutcome: Codable, Hashable, Sendable {
    public enum Result: String, Codable, Hashable, Sendable, CaseIterable {
        case ok, refused, asked, failed, cancelled
    }

    public var result: Result
    // The error's case.
    public var error: String?
    // Absent for a request that carries a secret.
    public var text: String?
    public var operation: String?
    public var reason: String?
    public var question: String?

    public init(
        _ result: Result, error: String? = nil, text: String? = nil, operation: String? = nil, reason: String? = nil,
        question: String? = nil
    ) {
        self.result = result
        self.error = error
        self.text = text.map { GuestText.capped(GuestText.escaped($0)) }
        self.operation = operation.map { GuestText.capped(GuestText.escaped($0)) }
        self.reason = reason
        self.question = question
    }

    public static let ok = AuditOutcome(.ok)
}

// A value of a record's detail: plain JSON, whose strings a builder escaped and cut.
public enum AuditValue: Hashable, Sendable {
    case string(String)
    case integer(Int64)
    case bool(Bool)
    case array([AuditValue])
    case object([String: AuditValue])

    public static let maximumBytes = 1024
    public static let maximumEntries = 64

    public init(_ text: String) {
        self = .string(Self.cut(GuestText.escaped(text)))
    }

    public init(_ number: some BinaryInteger) {
        self = .integer(Int64(clamping: number))
    }

    public init(_ flag: Bool) {
        self = .bool(flag)
    }

    // At most `maximumEntries`, and an object with the count left out after them.
    public static func list(_ values: [AuditValue]) -> AuditValue {
        guard values.count > maximumEntries else { return .array(values) }
        return .array(
            Array(values.prefix(maximumEntries)) + [.object(["more": .integer(Int64(values.count - maximumEntries))])])
    }

    public static func texts(_ values: [String]) -> AuditValue {
        list(values.map { AuditValue($0) })
    }

    static func cut(_ text: String) -> String {
        guard text.utf8.count > maximumBytes else { return text }
        var result = ""
        for character in text {
            guard result.utf8.count + character.utf8.count + 3 <= maximumBytes else { break }
            result.append(character)
        }
        return result + "…"
    }

    public var string: String? {
        if case .string(let text) = self { text } else { nil }
    }

    public var integer: Int64? {
        if case .integer(let number) = self { number } else { nil }
    }

    public var bool: Bool? {
        if case .bool(let flag) = self { flag } else { nil }
    }

    public subscript(_ key: String) -> AuditValue? {
        if case .object(let members) = self { members[key] } else { nil }
    }
}

extension AuditValue: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let flag = try? container.decode(Bool.self) {
            self = .bool(flag)
        } else if let number = try? container.decode(Int64.self) {
            self = .integer(number)
        } else if let text = try? container.decode(String.self) {
            self = .string(text)
        } else if let values = try? container.decode([AuditValue].self) {
            self = .array(values)
        } else {
            self = .object(try container.decode([String: AuditValue].self))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let text): try container.encode(text)
        case .integer(let number): try container.encode(number)
        case .bool(let flag): try container.encode(flag)
        case .array(let values): try container.encode(values)
        case .object(let members): try container.encode(members)
        }
    }
}

extension AuditValue: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByBooleanLiteral {
    public init(stringLiteral value: String) {
        self.init(value)
    }

    public init(integerLiteral value: Int64) {
        self = .integer(value)
    }

    public init(booleanLiteral value: Bool) {
        self = .bool(value)
    }
}

extension AuditRecord: CustomStringConvertible {
    // One line of `osmates audit show`: when, which record, who, the tool, the machine, what and how it ended.
    public var description: String {
        var parts = [time, "#\(seq)", type.rawValue]
        if let by {
            parts.append(by.shown)
        }
        if let tool {
            parts.append("\(tool.name)#\(tool.call)")
        }
        if let machine {
            parts.append(machine.name ?? machine.id?.description ?? "")
        }
        if let op {
            parts.append(op)
        }
        if let ref {
            parts.append("for #\(ref)")
        }
        if let job {
            parts.append(job.description)
        }
        if let outcome {
            parts.append(outcome.shown)
        }
        if !detail.isEmpty {
            parts.append(Self.shown(detail))
        }
        return parts.joined(separator: " ")
    }

    private static func shown(_ detail: [String: AuditValue]) -> String {
        detail.keys.sorted().map { "\($0)=\(detail[$0]?.shown ?? "")" }.joined(separator: " ")
    }
}

extension AuditActor {
    var shown: String {
        switch kind {
        case .window, .osmatesd, .remote: kind.rawValue
        case .app: [kind.rawValue, session.map { "(\($0))" }].compactMap(\.self).joined(separator: " ")
        case .cli, .agent:
            [kind.rawValue, client.map { "“\($0)”" }, session.map { "(\($0))" }].compactMap(\.self).joined(
                separator: " ")
        case .guest: client.map { "guest “\($0)”" } ?? "guest"
        case .device:
            [kind.rawValue, client.map { "“\($0)”" }, session.map { "(\($0))" }].compactMap(\.self).joined(
                separator: " ")
        }
    }
}

extension AuditOutcome {
    var shown: String {
        [
            result.rawValue, error, operation, reason, question.map { "question \($0)" }, text.map { "“\($0)”" },
        ].compactMap(\.self).joined(separator: " ")
    }
}

extension AuditValue {
    var shown: String {
        switch self {
        case .string(let text): text.contains(" ") || text.isEmpty ? "“\(text)”" : text
        case .integer(let number): String(number)
        case .bool(let flag): String(flag)
        case .array(let values): "[" + values.map(\.shown).joined(separator: ", ") + "]"
        case .object(let members):
            "{" + members.keys.sorted().map { "\($0)=\(members[$0]?.shown ?? "")" }.joined(separator: " ") + "}"
        }
    }
}
