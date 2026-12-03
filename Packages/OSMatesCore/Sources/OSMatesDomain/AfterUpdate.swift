import Foundation

// Written by the build that drained, read by the next (ADR-0093 point 4): the machine in whose bundle it is goes back
// to running once an osmatesd that is not outdated starts.
public struct AfterUpdate: Codable, Hashable, Sendable {
    public enum Action: String, Codable, Hashable, Sendable {
        // From the memory the update saved.
        case resume
        // From its disk.
        case start

        // The bootstrap's rule for an action another build added.
        public init(from decoder: any Decoder) throws {
            self = Action(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .start
        }
    }

    public var action: Action
    public var version: String
    public var signature: String
    // Whether the machine's window was open, which it opens again with; nil opens it.
    public var opensWindow: Bool?
    // Whether its run left out the network device its configuration has, which it leaves out again; nil keeps it.
    public var withoutNetwork: Bool?

    enum CodingKeys: String, CodingKey {
        case action, version, signature, withoutNetwork
        case opensWindow = "window"
    }

    public init(
        action: Action, version: String, signature: String, opensWindow: Bool? = nil, withoutNetwork: Bool? = nil
    ) {
        self.action = action
        self.version = version
        self.signature = signature
        self.opensWindow = opensWindow
        self.withoutNetwork = withoutNetwork
    }

    public init(action: Action, build: AppBuild, run: StartOptions?) {
        self.init(
            action: action, version: build.version, signature: build.signature, opensWindow: run?.opensWindow,
            withoutNetwork: run?.withoutNetwork)
    }

    // The run's choices, which the machine comes back with (ADR-0093 point 10).
    public var startOptions: StartOptions {
        StartOptions(opensWindow: opensWindow ?? true, withoutNetwork: withoutNetwork ?? false)
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }

    public static func decode(_ data: Data) throws -> AfterUpdate {
        try JSONDecoder().decode(AfterUpdate.self, from: data)
    }
}
