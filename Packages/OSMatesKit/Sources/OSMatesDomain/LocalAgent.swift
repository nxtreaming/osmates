import Foundation

// A coding agent the person installed on this Mac, which speaks the Agent Client Protocol on its standard input and
// output (ADR-0200). OSMates starts it as the person and never installs, downloads or signs it in.
public struct LocalAgentProgram: Codable, Hashable, Sendable, Identifiable {
    public var name: String
    // An absolute path.
    public var executable: String
    public var arguments: [String]

    public init(name: String, executable: String, arguments: [String] = []) {
        self.name = name
        self.executable = executable
        self.arguments = arguments
    }

    public var id: String {
        ([executable] + arguments).joined(separator: "\u{0}")
    }
}

// The agents OSMates looks for, by the command each one's own installer puts on the PATH.
public enum LocalAgentCatalog {
    public struct Entry: Hashable, Sendable {
        public var name: String
        // Looked for in this order; the first found wins.
        public var commands: [String]
        public var arguments: [String]
    }

    public static let entries: [Entry] = [
        Entry(name: "Claude Code", commands: ["claude-agent-acp", "claude-code-acp"], arguments: []),
        Entry(name: "Codex", commands: ["codex-acp"], arguments: []),
        Entry(name: "Gemini CLI", commands: ["gemini"], arguments: ["--acp"]),
        Entry(name: "goose", commands: ["goose"], arguments: ["acp"]),
        Entry(name: "OpenCode", commands: ["opencode"], arguments: ["acp"]),
    ]

    // An app opened from the Finder has launchd's PATH, which holds none of these.
    public static func installerFolders(home: URL) -> [URL] {
        [
            home.appending(path: ".local/bin"), URL(filePath: "/opt/homebrew/bin"), URL(filePath: "/usr/local/bin"),
            home.appending(path: ".npm-global/bin"), home.appending(path: ".bun/bin"),
            home.appending(path: ".volta/bin"), home.appending(path: ".cargo/bin"),
        ]
    }
}
