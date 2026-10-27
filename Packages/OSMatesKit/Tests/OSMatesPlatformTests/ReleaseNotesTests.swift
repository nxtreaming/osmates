import Foundation
import Testing

// scripts/release.sh's notes: the release's own text, then the known issues of docs/guide, the unsigned Windows agent
// among them, then the open-source links (ADR-0089, ADR-0092), then the release before on the channel (ADR-0094).
@Suite(.timeLimit(.minutes(1))) struct ReleaseNotesTests {
    static let repository = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static let guide = "https://osmates.com/docs/windows-guest-agent"

    struct Outcome {
        var status: Int32
        var error: String
    }

    // Sourced, release.sh only defines its steps; the script runs one of them, in `root` instead of the repository
    // when one is given.
    static func release(
        _ script: String, in folder: URL, root: URL? = nil, environment: [String: String] = [:]
    ) throws -> Outcome {
        let process = Process()
        process.executableURL = URL(filePath: "/bin/bash")
        process.arguments = [
            "-c", "source \"$1\"; OUT=\"$2\"; ROOT=\"${3:-$ROOT}\"; \(script)", "release",
            repository.appending(path: "scripts/release.sh").path, folder.path, root?.path ?? "",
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
        for name in ["feed", "beside", "root/docs/releases", "root/docs/guide"] {
            try FileManager.default.createDirectory(at: folder.appending(path: name), withIntermediateDirectories: true)
        }
        return folder
    }

    // The notes of 9.8.7 with these known issues, in a scratch root, after the fetch of `appcast` on `channel`.
    static func notes(
        knownIssues: String, environment: [String: String] = [:], appcast: String? = nil, channel: String = ""
    ) throws -> (outcome: Outcome, notes: String?) {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let root = folder.appending(path: "root")
        try Data(knownIssues.utf8).write(to: root.appending(path: "docs/guide/known-issues.md"))
        try Data("## Fixed\n\n- A thing.\n".utf8).write(to: root.appending(path: "docs/releases/9.8.7.md"))
        if let appcast {
            try Data(appcast.utf8).write(to: folder.appending(path: "feed/appcast.xml"))
        }

        let outcome = try release(
            "VERSION=9.8.7; CHANNEL=\(channel); notes", in: folder, root: root, environment: environment)
        let notes = try? String(contentsOf: folder.appending(path: "feed/OSMates-9.8.7.md"), encoding: .utf8)
        return (outcome, notes)
    }

    static let linked = """

        ## A thing with links

        See [a section](network.md#start-a-machine), [the index's](index.md#get-started) and [the index](index.md).

        No workaround yet.

        """

    @Test func notesListTheKnownIssues() throws {
        let knownIssues = try String(
            contentsOf: Self.repository.appending(path: "docs/guide/known-issues.md"), encoding: .utf8)

        let (outcome, written) = try Self.notes(knownIssues: knownIssues + Self.linked)
        let notes = try #require(written, "\(outcome.error)")

        #expect(outcome.status == 0, "\(outcome.error)")
        #expect(notes.hasPrefix("## Fixed\n\n- A thing.\n"), "\(notes)")
        let issues = try #require(notes.range(of: "\n## Known issues\n"))
        let software = try #require(notes.range(of: "\n## Open-source software\n"))
        #expect(issues.upperBound < software.lowerBound, "\(notes)")
        let sections = knownIssues.components(separatedBy: "\n").filter { $0.hasPrefix("## ") }
        #expect(!sections.isEmpty)
        for section in sections {
            let heading = try #require(notes.range(of: "\n#" + section + "\n"), "\(section) is not in the notes")
            #expect(issues.upperBound < heading.lowerBound && heading.upperBound < software.lowerBound)
        }
        #expect(notes.contains("isn't signed"), "\(notes)")
        #expect(notes.contains("](\(Self.guide))"), "\(notes)")
        for link in [
            "[a section](https://osmates.com/docs/network#start-a-machine)",
            "[the index's](https://osmates.com/docs#get-started)", "[the index](https://osmates.com/docs).",
        ] {
            #expect(notes.contains(link), "\(notes)")
        }
        let relative = notes.matches(of: /\]\(([^)]*)\)/).map { String($0.1) }.filter { !$0.hasPrefix("https://") }
        #expect(relative.isEmpty, "\(relative)")
    }

    static let agentIssue = "# Known issues\n\nThe problems.\n\n## The agent\n\n[Allow it](windows-guest-agent.md).\n"

    // 0.1.0 and 0.2.0 on the default channel, and 0.3.0 on beta.
    static let feed = """
        <?xml version="1.0" standalone="yes"?>
        <rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0">
            <channel>
                <title>OSMates</title>
                <item><title>0.3.0</title><sparkle:version>0.3.0</sparkle:version><sparkle:channel>beta</sparkle:channel></item>
                <item><title>0.2.0</title><sparkle:version>0.2.0</sparkle:version></item>
                <item><title>0.1.0</title><sparkle:version>0.1.0</sparkle:version></item>
            </channel>
        </rss>
        """

    static let wayBack =
        "[Go back to an earlier version](https://osmates.com/docs/snapshots#go-back-to-an-earlier-version)"

    // A stable release's users never had the beta that came after their last release.
    @Test func linksTheEarlierStableRelease() throws {
        let (outcome, written) = try Self.notes(knownIssues: Self.agentIssue, appcast: Self.feed)
        let notes = try #require(written, "\(outcome.error)")

        #expect(outcome.status == 0, "\(outcome.error)")
        let software = try #require(notes.range(of: "\n## Open-source software\n"))
        let earlier = try #require(notes.range(of: "\n## Earlier version\n"), "\(notes)")
        #expect(software.upperBound < earlier.lowerBound)
        #expect(
            notes[earlier.upperBound...].contains(
                "- [OSMates 0.2.0](https://downloads.osmates.com/OSMates-0.2.0.dmg), the release before this one\n"
                    + "- \(Self.wayBack)\n"), "\(notes)")
        #expect(notes.hasSuffix("- \(Self.wayBack)\n"), "\(notes)")
    }

    @Test func linksTheNewestReleaseForABeta() throws {
        let (outcome, written) = try Self.notes(knownIssues: Self.agentIssue, appcast: Self.feed, channel: "beta")
        let notes = try #require(written, "\(outcome.error)")

        #expect(outcome.status == 0, "\(outcome.error)")
        #expect(notes.contains("- [OSMates 0.3.0](https://downloads.osmates.com/OSMates-0.3.0.dmg)"), "\(notes)")
    }

    @Test func aFirstReleaseLinksNoEarlierVersion() throws {
        let (outcome, written) = try Self.notes(knownIssues: Self.agentIssue)
        let notes = try #require(written, "\(outcome.error)")

        #expect(outcome.status == 0, "\(outcome.error)")
        #expect(!notes.contains("Earlier version") && !notes.contains("go-back"), "\(notes)")
    }

    @Test func refusesNotesThatDoNotLinkTheWindowsAgentGuide() throws {
        let (outcome, _) = try Self.notes(knownIssues: "# Known issues\n\nThe problems.\n" + Self.linked)

        #expect(
            outcome.status == 1 && outcome.error.contains("the notes do not link \(Self.guide)"), "\(outcome.error)")
    }

    @Test func refusesNotesWithARelativeLink() throws {
        let knownIssues = """
            # Known issues

            The problems.

            ## The agent

            Workaround: see [the guide](windows-guest-agent.md) and [why](../adr/0001-x.md).

            """

        let (outcome, _) = try Self.notes(knownIssues: knownIssues)

        #expect(
            outcome.status == 1 && outcome.error.contains("the notes keep a relative link: ](../adr/0001-x.md)"),
            "\(outcome.error)")
    }

    // A trial release's downloads, such as scripts/test-appcast.sh's, are file URLs.
    @Test func notesTakeATrialFeedsLinks() throws {
        let (outcome, notes) = try Self.notes(
            knownIssues: Self.agentIssue, environment: ["OSMATES_DOWNLOADS": "file:///tmp/osmates-trial/"])

        #expect(outcome.status == 0, "\(outcome.error)")
        #expect(notes?.contains("](file:///tmp/osmates-trial/OSMates-9.8.7.spdx.json)") == true, "\(notes ?? "")")
    }

    @Test func refusesAReleaseWithoutItsNotes() throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }

        // Set empty, as preflight checks it first.
        let outcome = try Self.release(
            "VERSION=9.8.7; preflight", in: folder, environment: ["OSMATES_WINDOWS_AGENT": ""])

        #expect(outcome.status == 1 && outcome.error.contains("docs/releases/9.8.7.md is missing"), "\(outcome.error)")
    }

    static func releaseNotes() -> [String] {
        let folder = repository.appending(path: "docs/releases")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.filter { !$0.hasPrefix(".") }.sorted()
    }

    // Keep a Changelog's headings, under the version Sparkle and the changelog already show.
    @Test func releaseNotesUseKeepAChangelogHeadings() throws {
        let folder = Self.repository.appending(path: "docs/releases")
        for name in Self.releaseNotes() {
            #expect(name.wholeMatch(of: /[0-9]+\.[0-9]+\.[0-9]+\.md/) != nil, "docs/releases/\(name)")
            let text = try String(contentsOf: folder.appending(path: name), encoding: .utf8)
            for (index, line) in text.components(separatedBy: "\n").enumerated() where line.hasPrefix("#") {
                #expect(
                    line.wholeMatch(of: /## (Added|Changed|Deprecated|Removed|Fixed|Security)/) != nil,
                    "docs/releases/\(name):\(index + 1): \(line)")
            }
        }
    }

    // Sparkle shows the notes without the repository, so release.sh refuses a link without a scheme; CI finds one
    // before the tag does.
    @Test func releaseNotesLinkOnlyURLs() throws {
        let folder = Self.repository.appending(path: "docs/releases")
        for name in Self.releaseNotes() {
            let text = try String(contentsOf: folder.appending(path: name), encoding: .utf8)
            for (index, line) in text.components(separatedBy: "\n").enumerated() {
                for match in line.matches(of: /\]\(([^)]*)\)/)
                where match.1.firstMatch(of: /^[a-z][a-z0-9+.-]*:/) == nil {
                    Issue.record("docs/releases/\(name):\(index + 1): \(match.1) is not a URL")
                }
            }
        }
    }

    // The site publishes docs/guide/<page>.md at https://osmates.com/docs/<page> (ADR-0092).
    @Test func theGuideIsInTheRepository() throws {
        let url = try #require(URL(string: Self.guide))
        #expect(url.absoluteString.hasPrefix("https://osmates.com/docs/"))
        let source = Self.repository.appending(path: "docs/guide/\(url.lastPathComponent).md")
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
