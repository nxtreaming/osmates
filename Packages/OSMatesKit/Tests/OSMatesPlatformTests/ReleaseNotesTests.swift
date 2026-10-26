import Foundation
import Testing

// scripts/release.sh's notes say every release's Windows agent is unsigned and link to what that means (ADR-0089).
@Suite(.timeLimit(.minutes(1))) struct ReleaseNotesTests {
    static let repository = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static let guide = "https://osmates.com/docs/windows-guest-agent"

    struct Outcome {
        var status: Int32
        var error: String
    }

    // Sourced, release.sh only defines its steps; the script runs one of them.
    static func release(_ script: String, in folder: URL, environment: [String: String] = [:]) throws -> Outcome {
        let process = Process()
        process.executableURL = URL(filePath: "/bin/bash")
        process.arguments = [
            "-c", "source \"$1\"; OUT=\"$2\"; \(script)", "release",
            repository.appending(path: "scripts/release.sh").path, folder.path,
        ]
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
        let error = Pipe()
        process.standardError = error
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        let data = error.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return Outcome(status: process.terminationStatus, error: String(decoding: data, as: UTF8.self))
    }

    static func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "osmates-release-\(UUID().uuidString)")
        for name in ["feed", "beside"] {
            try FileManager.default.createDirectory(at: folder.appending(path: name), withIntermediateDirectories: true)
        }
        return folder
    }

    @Test func sayTheWindowsAgentIsUnsignedAndLinkTheGuide() throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }

        let outcome = try Self.release("VERSION=9.8.7; notes", in: folder)
        let notes = try String(contentsOf: folder.appending(path: "feed/OSMates-9.8.7.md"), encoding: .utf8)

        #expect(outcome.status == 0, "\(outcome.error)")
        let agent = try #require(notes.range(of: "## Windows guest agent\n\n`osmates-agent.exe`"))
        let software = try #require(notes.range(of: "## Open-source software"))
        #expect(agent.upperBound < software.lowerBound, "\(notes)")
        #expect(notes.contains("is not signed"), "\(notes)")
        #expect(notes.contains("](\(Self.guide))"), "\(notes)")
    }

    // The site publishes docs/<page>.md at https://osmates.com/docs/<page> (RL-04).
    @Test func theGuideIsInTheRepository() throws {
        let url = try #require(URL(string: Self.guide))
        #expect(url.absoluteString.hasPrefix("https://osmates.com/docs/"))
        let source = Self.repository.appending(path: "docs/\(url.lastPathComponent).md")
        #expect(FileManager.default.fileExists(atPath: source.path), "\(source.path)")
    }

    @Test func refusesASignedWindowsAgent() throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }

        let outcome = try Self.release(
            "VERSION=9.8.7; preflight", in: folder, environment: ["OSMATES_WINDOWS_AGENT": "/tmp/agent.exe"])

        #expect(outcome.status == 1 && outcome.error.contains("unset OSMATES_WINDOWS_AGENT"), "\(outcome.error)")
    }
}
