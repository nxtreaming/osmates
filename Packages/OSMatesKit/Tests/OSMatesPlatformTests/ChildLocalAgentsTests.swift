import Foundation
import OSMatesApplication
import OSMatesDomain
import Testing

@testable import OSMatesPlatform

// The person's agent as a child process on a socket pair, and where it is found (ADR-0200).
@Suite(.timeLimit(.minutes(1))) struct ChildLocalAgentsTests {
    let home: URL

    init() throws {
        home = FileManager.default.temporaryDirectory.appending(path: "local-agents-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    func executable(_ path: String) throws -> URL {
        let file = home.appending(path: path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        return file
    }

    @Test func linesGoBothWaysAndTheEndOfInputEndsTheAgent() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let agents = ChildLocalAgents(environment: ["PATH": "/usr/bin:/bin"], home: home)
        let process = try agents.start(
            LocalAgentProgram(name: "cat", executable: "/bin/cat"), in: home.path(percentEncoded: false))
        #expect(await process.channel.send(Data(#"{"jsonrpc":"2.0","id":0,"method":"initialize"}"#.utf8)))
        var lines = process.channel.lines.makeAsyncIterator()
        #expect(await lines.next() == Data(#"{"jsonrpc":"2.0","id":0,"method":"initialize"}"#.utf8))
        process.channel.finishWriting()
        #expect(await lines.next() == nil)
        let exit = await process.exited()
        #expect(exit.status == 0 && exit.signal == nil)
    }

    @Test func itsErrorsAndStatusComeWithItsEnd() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let agents = ChildLocalAgents(environment: [:], home: home)
        let process = try agents.start(
            LocalAgentProgram(name: "sh", executable: "/bin/sh", arguments: ["-c", "echo no key >&2; exit 3"]),
            in: home.path(percentEncoded: false))
        for await _ in process.channel.lines {}
        let exit = await process.exited()
        #expect(exit.status == 3)
        try await Task.sleep(for: .milliseconds(100))
        #expect(await process.exited().errors == "no key\n")
    }

    @Test func terminateEndsAnAgentThatKeepsRunning() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let agents = ChildLocalAgents(environment: [:], home: home)
        let process = try agents.start(
            LocalAgentProgram(name: "sleep", executable: "/bin/sleep", arguments: ["60"]),
            in: home.path(percentEncoded: false))
        process.terminate()
        let exit = await process.exited()
        #expect(exit.signal == SIGTERM)
    }

    @Test func aProgramThatCantRunIsRefusedBeforeItStarts() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let agents = ChildLocalAgents(environment: [:], home: home)
        #expect(throws: LocalAgentFailure.self) {
            try agents.start(LocalAgentProgram(name: "gone", executable: "/nowhere/agent"), in: "/")
        }
        #expect(throws: LocalAgentFailure.self) {
            try agents.start(LocalAgentProgram(name: "relative", executable: "bin/agent"), in: "/")
        }
    }

    @Test func installedAgentsAreFoundOnThePathThenInTheInstallersFolders() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let onPath = try executable("path/codex-acp")
        _ = try executable(".local/bin/codex-acp")
        let claude = try executable(".local/bin/claude-agent-acp")
        let gemini = try executable(".nvm/versions/node/v22.11.0/bin/gemini")
        _ = try executable(".nvm/versions/node/v9.0.0/bin/gemini")
        // The Mac's own Homebrew and /usr/local are left out, which may hold agents of the person's.
        let agents = ChildLocalAgents(
            environment: ["PATH": onPath.deletingLastPathComponent().path], home: home,
            installerFolders: LocalAgentCatalog.installerFolders(home: home).filter { $0.path.hasPrefix(home.path) })
        #expect(
            agents.installed() == [
                LocalAgentProgram(name: "Claude Code", executable: claude.path(percentEncoded: false)),
                LocalAgentProgram(name: "Codex", executable: onPath.path(percentEncoded: false)),
                LocalAgentProgram(
                    name: "Gemini CLI", executable: gemini.path(percentEncoded: false), arguments: ["--acp"]),
            ])
    }

    @Test func theAgentsFolderComesFirstOnItsPath() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let agents = ChildLocalAgents(environment: ["PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"], home: home)
        let environment = agents.childEnvironment(
            for: LocalAgentProgram(name: "Codex", executable: "/Users/me/.nvm/versions/node/v22/bin/codex-acp"))
        let path = environment["PATH"]?.split(separator: ":").map(String.init) ?? []
        #expect(path.first == "/Users/me/.nvm/versions/node/v22/bin")
        #expect(path.contains("/usr/bin") && path.contains(home.appending(path: ".local/bin").path))
        #expect(environment["LANG"] == "en_US.UTF-8")
        #expect(environment["HOME"] == home.path)
    }
}
