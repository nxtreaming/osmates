import Foundation

// A session `osmates mcp` hands to the build now at its path; its keys are in the bootstrap (ADR-0093 point 15).
public struct MCPHandoff: Codable, Hashable, Sendable {
    public static let variable = "OSMATES_MCP_HANDOFF"

    public var lines: [String]
    public var answered: [JSONValue]
    // JSONEncoder writes it in base64.
    public var unread: Data
    // Answers the client has not had yet, which go to it first: a paired Mac's command whose connection was cut
    // (ADR-0151 point 6).
    public var replies: [String]

    public init(lines: [String], answered: [JSONValue], unread: Data, replies: [String] = []) {
        self.lines = lines
        self.answered = answered
        self.unread = unread
        self.replies = replies
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    public static func decode(_ data: Data) throws -> MCPHandoff {
        try JSONDecoder().decode(MCPHandoff.self, from: data)
    }
}

// The client's lines that make a session, as a handoff replays them.
struct MCPSessionLines {
    var initialize: (line: JSONValue, id: JSONValue)?
    var initialized: Data?
    var setLevel: (line: Data, id: JSONValue)?
    var subscriptions: [String: (line: Data, id: JSONValue)] = [:]
    var listens: [JSONValue: Data] = [:]

    // `version` is the one the server agreed, which the replayed initialize asks for.
    func lines(agreed version: String?) -> (lines: [Data], answered: [JSONValue]) {
        var lines: [Data] = []
        var answered: [JSONValue] = []
        if let initialize, let data = try? Self.encoder.encode(Self.asking(version, in: initialize.line)) {
            lines.append(data)
            answered.append(initialize.id)
        }
        if let initialized {
            lines.append(initialized)
        }
        if let setLevel {
            lines.append(setLevel.line)
            answered.append(setLevel.id)
        }
        for (_, subscription) in subscriptions.sorted(by: { $0.key < $1.key }) {
            lines.append(subscription.line)
            answered.append(subscription.id)
        }
        lines += listens.values
        return (lines, answered)
    }

    // Its keys in order, so the same session gives the same lines each time.
    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return encoder
    }()

    private static func asking(_ version: String?, in line: JSONValue) -> JSONValue {
        guard let version, case .object(var members) = line, case .object(var params)? = members["params"] else {
            return line
        }
        params["protocolVersion"] = .string(version)
        members["params"] = .object(params)
        return .object(members)
    }
}
