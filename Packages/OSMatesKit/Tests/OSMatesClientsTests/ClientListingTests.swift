import Foundation
import OSMatesClients
import Testing

@Suite struct ClientListingTests {
    static let osmates = "/Applications/OSMates.app/Contents/Helpers/osmates"
    static let ids = [
        "claude-code", "claude-desktop", "codex", "gemini", "antigravity", "grok", "cursor", "vscode", "devin", "cline",
        "zed", "opencode", "xcode", "hermes",
    ]

    static func home() throws -> URL {
        let home = FileManager.default.temporaryDirectory.appending(
            path: "osmates-listing-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        return home
    }

    static func write(_ text: String, to path: String, in home: URL) throws {
        let url = home.appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    // Claude Code registered with this osmates, Codex with another one's read-only profile, and Cursor's file
    // unreadable.
    static func registeredHome() throws -> URL {
        let home = try home()
        try write(
            #"{"mcpServers": {"osmates": {"type": "stdio", "command": "\#(osmates)", "args": ["mcp"], "env": {}}}}"#,
            to: ".claude.json", in: home)
        try write(
            """
            [mcp_servers.osmates]
            command = "/Users/someone/OSMates.app/Contents/Helpers/osmates"
            args = ["mcp", "--profile", "read-only"]

            """, to: ".codex/config.toml", in: home)
        try write("{", to: ".cursor/mcp.json", in: home)
        return home
    }

    static func listing(home: URL) -> ClientListing {
        ClientListing(registrar: ClientRegistrar(home: home, environment: [:]), executable: osmates)
    }

    @Test func listsEveryClientWithItsFiles() throws {
        let home = try Self.registeredHome()
        defer { try? FileManager.default.removeItem(at: home) }

        let listing = Self.listing(home: home)

        #expect(listing.clients.map(\.id) == Self.ids)
        let clients = Dictionary(uniqueKeysWithValues: listing.clients.map { ($0.id, $0) })
        let claude = try #require(clients["claude-code"])
        #expect(claude.installed == true)
        #expect(claude.files.map(\.path) == ["~/.claude.json"])
        #expect(claude.files.first?.registered?.profile == "full")
        #expect(claude.files.first?.registered?.thisOSMates == true)
        let codex = try #require(clients["codex"])
        #expect(codex.installed == true)
        #expect(codex.files.map(\.path) == ["~/.codex/config.toml"])
        #expect(codex.files.first?.registered?.profile == "read-only")
        #expect(codex.files.first?.registered?.thisOSMates == false)
        #expect(clients["cursor"]?.installed == nil)
        #expect(clients["gemini"]?.installed == false)
        #expect(clients["xcode"]?.files.map(\.path).allSatisfy { $0.hasPrefix("~/Library/Developer/Xcode/") } == true)
        #expect(listing.clients.flatMap(\.files).allSatisfy { $0.path.hasPrefix("~/") })

        let rows = listing.table.split(separator: "\n").map {
            $0.split(separator: " ", omittingEmptySubsequences: true)
        }
        #expect(rows.first == ["ID", "NAME", "INSTALLED", "REGISTERED", "CONFIGURATION"])
        #expect(rows.contains(["claude-code", "Claude", "Code", "yes", "full", "~/.claude.json"]))
        #expect(rows.contains(["codex", "Codex", "yes", "read-only,", "another", "osmates", "~/.codex/config.toml"]))
        #expect(rows.contains(["cursor", "Cursor", "?", "unreadable", "~/.cursor/mcp.json"]))
        #expect(rows.contains(["gemini", "Gemini", "CLI", "no", "no", "~/.gemini/settings.json"]))

        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(listing.clients)) as? [[String: Any]]
        let cursor = try #require(json?.first { $0["id"] as? String == "cursor" })
        #expect(cursor["installed"] == nil)
        let gemini = try #require(json?.first { $0["id"] as? String == "gemini" })
        #expect(gemini["installed"] as? Bool == false)
        let file = try #require((gemini["files"] as? [[String: Any]])?.first)
        #expect(file["path"] as? String == "~/.gemini/settings.json")
        #expect(file["registered"] == nil)
    }

    // docs/reference/mcp.json keeps only the ids and names, which scripts/check/docs-reference.sh compares between the
    // caller's environment and an empty one.
    @Test func namesDoNotDependOnTheHome() throws {
        let registered = try Self.registeredHome()
        let empty = try Self.home()
        defer {
            try? FileManager.default.removeItem(at: registered)
            try? FileManager.default.removeItem(at: empty)
        }

        let one = Self.listing(home: registered)
        let other = Self.listing(home: empty)

        #expect(one.clients.map(\.id) == other.clients.map(\.id))
        #expect(one.clients.map(\.name) == other.clients.map(\.name))
        #expect(one.clients.map(\.installed) != other.clients.map(\.installed))
        #expect(one.clients.map { $0.files.map(\.registered) } != other.clients.map { $0.files.map(\.registered) })
    }

    // The app reads the same profile: arguments that name none show as they are.
    @Test func showsArgumentsThatNameNoProfile() throws {
        let home = try Self.home()
        defer { try? FileManager.default.removeItem(at: home) }
        try Self.write(
            #"{"mcpServers": {"osmates": {"command": "\#(Self.osmates)", "args": ["mcp", "--profile", "all"]}}}"#,
            to: ".cursor/mcp.json", in: home)

        let cursor = try #require(Self.listing(home: home).clients.first { $0.id == "cursor" })

        let registered = try #require(cursor.files.first?.registered)
        #expect(registered.profile == "mcp --profile all" && registered.thisOSMates)
    }
}
