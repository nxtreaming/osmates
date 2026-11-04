import Foundation
import OSMatesClients
import OSMatesDomain
import OSMatesTesting
import Synchronization
import Testing

// Where the registrar finds `claude` and how it runs it, for the app opened from the Finder too (ADR-0107 point 2).
@Suite(.timeLimit(.minutes(1))) struct ClaudeSearchTests {
    final class Runs: Sendable {
        let calls = Mutex<[(executable: URL, environment: [String: String])]>([])
    }

    let home: URL
    let runs = Runs()
    let osmates = ServerCommand.osmates(path: "/bin/osmates", profile: .operator)

    init() throws {
        home = FileManager.default.temporaryDirectory.appending(
            path: "osmates-claude-search-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    @discardableResult
    func claude(in folder: String) throws -> URL {
        let file = home.appending(path: folder).appending(path: "claude")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        return file
    }

    func registrar(path: String = "", searchFolders: [URL]? = nil) -> ClientRegistrar {
        let runs = runs
        return ClientRegistrar(home: home, environment: ["PATH": path], searchFolders: searchFolders) {
            executable, _, environment in
            runs.calls.withLock { $0.append((executable, environment)) }
        }
    }

    func plan(_ registrar: ClientRegistrar) throws -> ClientPlan {
        try registrar.plan(installing: osmates, in: try #require(registrar.client(withID: "claude-code")))
    }

    @Test func findsClaudeInTheFoldersItsInstallersUse() throws {
        let installed = try claude(in: ".local/bin")
        #expect(try plan(registrar()).commands.first?.executable == installed)
    }

    @Test func prefersPATH() throws {
        try claude(in: ".local/bin")
        let onPath = try claude(in: "tools")
        let path = "/nonexistent:" + onPath.deletingLastPathComponent().path
        #expect(try plan(registrar(path: path)).commands.first?.executable == onPath)
    }

    @Test func searchesOnlyTheFoldersGiven() throws {
        let onPath = try claude(in: "tools")
        let registrar = registrar(
            path: onPath.deletingLastPathComponent().path, searchFolders: [home.appending(path: ".local/bin")])
        #expect(throws: ClientError.commandNotFound("claude")) { try plan(registrar) }
    }

    // Claude Code's file is read before its command runs: another Mac's entry of that name stays (ADR-0151 point 6).
    @Test func anotherMacsEntryIsLeftToIt() throws {
        try claude(in: ".local/bin")
        let file = home.appending(path: ".claude.json")
        try Data(
            #"{"mcpServers": {"osmates-mac-a": {"type": "stdio", "command": "/bin/osmates", "args": ["mcp", "--mac", "Mac A"], "env": {}}}}"#
                .utf8
        ).write(to: file)
        let registrar = registrar()
        let client = try #require(registrar.client(withID: "claude-code"))
        #expect(throws: ClientError.otherMacsEntry(file, name: "osmates-mac-a", mac: "Mac A")) {
            try registrar.plan(installing: .osmates(path: "/bin/osmates", profile: .full, mac: "Mac-A"), in: client)
        }
        let same = try registrar.plan(
            installing: .osmates(path: "/bin/osmates", profile: .operator, mac: "Mac A"), in: client)
        #expect(
            same.commands.map { Array($0.arguments.prefix(5)) } == [
                ["mcp", "remove", "-s", "user", "osmates-mac-a"], ["mcp", "add-json", "-s", "user", "osmates-mac-a"],
            ])
    }

    @Test func saysClaudeIsMissing() throws {
        let registrar = registrar(searchFolders: [home.appending(path: ".local/bin")])
        #expect(throws: ClientError.commandNotFound("claude")) { try plan(registrar) }
    }

    @Test func runsClaudeWithItsFolderOnPATHAndTheHome() async throws {
        let installed = try claude(in: ".local/bin")
        let registrar = registrar(path: "/usr/bin:/bin")
        try await registrar.apply(try plan(registrar))
        let environment = try #require(runs.calls.withLock { $0.first?.environment })
        let folders = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        #expect(folders.first == installed.deletingLastPathComponent().path)
        #expect(folders.contains("/opt/homebrew/bin") && folders.contains("/usr/bin"))
        #expect(Set(folders).count == folders.count)
        #expect(environment["HOME"] == home.path)
    }

    @Test func endsACommandPastItsTime() async throws {
        let start = ContinuousClock.now
        await #expect(throws: ClientError.timedOut("sleep 30", limit: .milliseconds(200))) {
            try await ClientRegistrar.runProcess(
                URL(filePath: "/bin/sleep"), ["30"], environment: [:], limit: .milliseconds(200))
        }
        #expect(ContinuousClock.now - start < .seconds(10))
    }

    // A program the command started in the background holds its output open.
    @Test func endsOnceTheCommandEndsWhateverItStarted() async throws {
        let start = ContinuousClock.now
        try await ClientRegistrar.runProcess(
            URL(filePath: "/bin/sh"), ["-c", "echo started; sleep 30 &"], environment: [:], limit: .seconds(20))
        #expect(ContinuousClock.now - start < .seconds(10))
    }

    @Test func endsPastItsTimeWhateverTheCommandStarted() async throws {
        let start = ContinuousClock.now
        await #expect(throws: ClientError.timedOut("sh -c sleep 30 & sleep 30", limit: .milliseconds(200))) {
            try await ClientRegistrar.runProcess(
                URL(filePath: "/bin/sh"), ["-c", "sleep 30 & sleep 30"], environment: [:], limit: .milliseconds(200))
        }
        #expect(ContinuousClock.now - start < .seconds(10))
    }

    @Test func saysWhatAFailedCommandPrinted() async throws {
        let script = "echo out; echo no such scope >&2; exit 3"
        await #expect(throws: ClientError.commandFailed("sh -c \(script)", "out\nno such scope")) {
            try await ClientRegistrar.runProcess(URL(filePath: "/bin/sh"), ["-c", script], environment: [:])
        }
    }

    @Test func endsACommandWhenCancelled() async throws {
        let start = ContinuousClock.now
        let running = Task {
            try await ClientRegistrar.runProcess(URL(filePath: "/bin/sleep"), ["30"], environment: [:])
        }
        try await Task.sleep(for: .milliseconds(200))
        running.cancel()
        await #expect(throws: CancellationError.self) { try await running.value }
        #expect(ContinuousClock.now - start < .seconds(10))
    }
}

// The entry the app writes and `osmates mcp install` writes, which the listing reads back with its profile.
@Suite(.timeLimit(.minutes(1))) struct ServerCommandTests {
    @Test(arguments: AgentProfile.allCases)
    func buildsTheSameEntryForTheAppAndTheCommandLine(_ profile: AgentProfile) async throws {
        let home = FileManager.default.temporaryDirectory.appending(
            path: "osmates-server-command-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: home) }
        let path = "/Applications/OSMates.app/Contents/Helpers/osmates"
        let command = ServerCommand.osmates(path: path, profile: profile)
        #expect(command.profile == profile)
        let registrar = ClientRegistrar(home: home, environment: [:])
        let cursor = try #require(registrar.client(withID: "cursor"))
        try await registrar.apply(try registrar.plan(installing: command, in: cursor))
        let listing = ClientListing(registrar: registrar, executable: path)
        let registered = try #require(listing.clients.first { $0.id == "cursor" }?.files.first?.registered)
        #expect(registered.profile == profile.rawValue && registered.thisOSMates)
        #expect(
            cursor.installCommand(osmates: path, profile: profile)
                == "'\(path)' mcp install cursor" + (profile == .full ? "" : " --profile \(profile.rawValue)"))
    }
}

// What the app's sheet and the command line both print of a client's failure (ADR-0104).
@Suite(.timeLimit(.minutes(1))) struct ClientErrorTests {
    @Test func namesNoOSMatesCommand() throws {
        let vocabulary = try ReferenceVocabulary(repository: ReferenceVocabulary.repository(of: #filePath))
        let file = URL(filePath: "/Users/dat/.cursor/mcp.json")
        let errors: [ClientError] = [
            .malformedFile(file, "line 3: a value was expected."), .changedSincePlan(file),
            .commandNotFound("claude"), .commandFailed("claude mcp add-json", "Error: no such scope"),
            .timedOut("claude mcp add-json", limit: .seconds(60)), .writeFailed(file, "the disk is full"),
            .readOnly(file, .add("Include ~/.osmates/ssh/config")),
            .readOnly(file, .remove("Include ~/.osmates/ssh/config")),
            .addedByThePerson(file, line: "Include ~/.osmates/ssh/config"),
            .missingProfile(URL(filePath: "/Users/dat/.hermes/profiles/typo")),
            .otherMacsEntry(file, name: "osmates-mac-a", mac: "Mac A"),
            .otherMacsEntry(file, name: "osmates-mac-a", mac: nil),
        ]
        for error in errors {
            #expect(vocabulary.ownWords(in: error.text.description).isEmpty, "\(error.text)")
            #expect(error.description == error.text.description)
        }
        #expect(ClientError.commandFailed("claude", "\u{1B}]52;c;x\u{7}").text.quotesGuest)
        #expect(ClientError.timedOut("claude mcp add-json", limit: .seconds(60)).description.contains("60"))
        #expect(ClientError.timedOut("claude mcp add-json", limit: .milliseconds(200)).description.contains("200"))
    }
}
