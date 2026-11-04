import Foundation

// A session osmates-remoted opened for an MCP client over HTTP: 128 random bits as 32 lowercase hexadecimal digits.
public struct RemoteSessionID: Hashable, Sendable, Codable, LosslessStringConvertible {
    public let rawValue: String

    public init() {
        rawValue = UUID().uuidString.lowercased().filter(\.isHexDigit)
    }

    public init?(_ description: String) {
        guard description.isASCIIHex(count: 32, allowingUppercase: false) else { return nil }
        rawValue = description
    }

    public var description: String { rawValue }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let text = try container.decode(String.self)
        guard let id = RemoteSessionID(text) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "\(text) is not a session id")
        }
        self = id
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

// `<pid>@<start>` or `remote:<id>` in the trail (ADR-0098, ADR-0150).
public enum AgentSessionID: Hashable, Sendable, Codable, LosslessStringConvertible {
    case process(MachineOwner)
    case remote(RemoteSessionID)

    static let remotePrefix = "remote:"

    public var process: MachineOwner? {
        if case .process(let owner) = self { owner } else { nil }
    }

    public var remote: RemoteSessionID? {
        if case .remote(let id) = self { id } else { nil }
    }

    public var description: String {
        switch self {
        case .process(let owner): "\(owner.processIdentifier)@\(Int(owner.startedAt.timeIntervalSince1970))"
        case .remote(let id): Self.remotePrefix + id.rawValue
        }
    }

    public init?(_ description: String) {
        if description.hasPrefix(Self.remotePrefix) {
            guard let id = RemoteSessionID(String(description.dropFirst(Self.remotePrefix.count))) else { return nil }
            self = .remote(id)
            return
        }
        let parts = description.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, parts.allSatisfy({ $0.isASCIIDigits() }), let pid = Int32(parts[0]),
            let seconds = Int64(parts[1])
        else { return nil }
        self = .process(
            MachineOwner(processIdentifier: pid, startedAt: Date(timeIntervalSince1970: TimeInterval(seconds))))
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let text = try container.decode(String.self)
        guard let id = AgentSessionID(text) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "\(text) is not an agent session")
        }
        self = id
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }
}
