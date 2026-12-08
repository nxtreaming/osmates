import Foundation
import Testing

// scripts/release/release.sh's notes: the release's own text, then the known issues of osmates/docs (ADR-0214), the
// unsigned Windows agent among them, then the open-source links (ADR-0089, ADR-0092), then the release before on the
// channel (ADR-0094).
@Suite(.timeLimit(.minutes(1))) struct ReleaseNotesTests {
    static let repository = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static let guide = "https://osmates.com/docs/windows-guest-agent"
    // Where a release of the tag v9.8.7-beta.1 names its files, its GitHub release (ADR-0230).
    static let downloads = ["OSMATES_DOWNLOADS": "https://github.com/osmates/osmates/releases/download/v9.8.7-beta.1/"]
    static let releases = "https://github.com/osmates/osmates/releases/download"

    struct Outcome {
        var status: Int32
        var error: String
    }

    // Sourced, release.sh, or another script, only defines its steps; the script runs one of them, in `root` instead of
    // the repository when one is given.
    static func release(
        _ script: String, in folder: URL, root: URL? = nil, environment: [String: String] = [:],
        sourcing file: String = "scripts/release/release.sh"
    ) throws -> Outcome {
        let process = Process()
        process.executableURL = URL(filePath: "/bin/bash")
        process.arguments = [
            "-c", "source \"$1\"; OUT=\"$2\"; ROOT=\"${3:-$ROOT}\"; \(script)", "release",
            repository.appending(path: file).path, folder.path, root?.path ?? "",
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
        for name in ["feed", "beside", "root/docs/releases"] {
            try FileManager.default.createDirectory(at: folder.appending(path: name), withIntermediateDirectories: true)
        }
        return folder
    }

    // The notes of 9.8.7 with these known issues, as known_issues leaves them in OUT, in a scratch root, after the fetch
    // of `appcast` and the published releases on `channel`.
    static func notes(
        knownIssues: String, environment: [String: String] = [:], appcast: String? = nil, channel: String = ""
    ) throws -> (outcome: Outcome, notes: String?) {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let root = folder.appending(path: "root")
        try Data(knownIssues.utf8).write(to: folder.appending(path: "known-issues.md"))
        try Data("## Fixed\n\n- A thing.\n".utf8).write(to: root.appending(path: "docs/releases/9.8.7.md"))
        if let appcast {
            try Data(appcast.utf8).write(to: folder.appending(path: "feed/appcast.xml"))
            try Data(Self.published.utf8).write(to: folder.appending(path: "feed/releases.json"))
        }

        let outcome = try release(
            "VERSION=9.8.7; CHANNEL=\(channel); notes", in: folder, root: root,
            environment: downloads.merging(environment) { $1 })
        let notes = try? String(contentsOf: folder.appending(path: "feed/OSMates-9.8.7.md"), encoding: .utf8)
        return (outcome, notes)
    }

    static let linked = """

        ## A thing with links

        See [a section](network.md#start-a-machine), [the index's](index.md#get-started) and [the index](index.md).

        No workaround yet.

        """

    @Test func notesListTheKnownIssues() throws {
        let knownIssues = Self.agentIssue + Self.linked

        let (outcome, written) = try Self.notes(knownIssues: knownIssues + Self.linked)
        let notes = try #require(written, "\(outcome.error)")

        #expect(outcome.status == 0, "\(outcome.error)")
        #expect(notes.hasPrefix("## Fixed\n\n- A thing.\n"), "\(notes)")
        let issues = try #require(notes.range(of: "\n## Known issues\n"))
        let software = try #require(notes.range(of: "\n## Open-source software\n"))
        #expect(issues.upperBound < software.lowerBound, "\(notes)")
        let sections = knownIssues.components(separatedBy: "\n").filter { $0.hasPrefix("## ") }
        #expect(sections.count == 2)
        for section in sections {
            let heading = try #require(notes.range(of: "\n#" + section + "\n"), "\(section) is not in the notes")
            #expect(issues.upperBound < heading.lowerBound && heading.upperBound < software.lowerBound)
        }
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

    // The releases with 0.2.0's and 0.3.0's disk images, as appcast.sh fetch lists them.
    static let published = """
        [{"tag_name": "v0.2.0", "assets": [{"name": "OSMates-0.2.0.dmg"}]},
         {"tag_name": "v0.3.0-beta.1", "assets": [{"name": "OSMates-0.3.0.dmg"}]}]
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
                "- [OSMates 0.2.0](\(Self.releases)/v0.2.0/OSMates-0.2.0.dmg), the release before this one\n"
                    + "- \(Self.wayBack)\n"), "\(notes)")
        #expect(notes.hasSuffix("- \(Self.wayBack)\n"), "\(notes)")
    }

    @Test func linksTheNewestReleaseForABeta() throws {
        let (outcome, written) = try Self.notes(knownIssues: Self.agentIssue, appcast: Self.feed, channel: "beta")
        let notes = try #require(written, "\(outcome.error)")

        #expect(outcome.status == 0, "\(outcome.error)")
        #expect(notes.contains("- [OSMates 0.3.0](\(Self.releases)/v0.3.0-beta.1/OSMates-0.3.0.dmg)"), "\(notes)")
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

    // The notes name the files under whatever downloads they are given, a trial's file URLs too.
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
            "VERSION=9.8.7; preflight", in: folder,
            environment: Self.downloads.merging(["OSMATES_WINDOWS_AGENT": ""]) { $1 })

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

    // A scratch repository with code and notes committed, for release.sh's soak gate (ADR-0118). Git reads no
    // configuration of the person's.
    struct Repository {
        static let environment = [
            "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1", "GIT_AUTHOR_NAME": "Soak",
            "GIT_AUTHOR_EMAIL": "soak@example.com", "GIT_COMMITTER_NAME": "Soak",
            "GIT_COMMITTER_EMAIL": "soak@example.com",
        ]

        let folder: URL
        var root: URL { folder.appending(path: "root") }

        init() throws {
            folder = try ReleaseNotesTests.folder()
            try git("init", "-q", "-b", "main")
            try write("Packages/OSMatesKit/Package.swift", "// one\n")
            try write("scripts/build.sh", "true\n")
            try write("docs/releases/9.8.7.md", "## Fixed\n\n- A thing.\n")
            try write("Configs/Shared.xcconfig", "MACOSX_DEPLOYMENT_TARGET = 26.4\n")
            try commit("The code")
        }

        func remove() {
            try? FileManager.default.removeItem(at: folder)
        }

        @discardableResult
        func git(_ arguments: String...) throws -> String {
            let process = Process()
            process.executableURL = URL(filePath: "/usr/bin/git")
            process.arguments = ["-C", root.path] + arguments
            process.environment = ProcessInfo.processInfo.environment.merging(Self.environment) { $1 }
            let output = Pipe()
            process.standardOutput = output
            process.standardError = output
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            try #require(process.terminationStatus == 0, "git \(arguments.joined(separator: " ")): \(text)")
            return text
        }

        func write(_ path: String, _ text: String) throws {
            let url = root.appending(path: path)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }

        @discardableResult
        func commit(_ message: String) throws -> String {
            try git("add", "-A")
            try git("commit", "-q", "-m", message)
            return try git("rev-parse", "HEAD")
        }

        // What scripts/release/release-soak.sh record copies to docs/soak, as the soak's record.json has these fields.
        func record(
            of commit: String, result: String = "passed", partial: Bool = false, build: String = "release",
            clean: Bool = true, macOS: String = "27.2 (26C100)"
        ) throws {
            try write(
                "docs/soak/9.8.7/apple-m4-pro-macos-\(macOS.prefix { $0 != "." }).json",
                """
                {
                  "build" : "\(build)",
                  "clean" : \(clean),
                  "commit" : "\(commit)",
                  "macOS" : "\(macOS)",
                  "partial" : \(partial),
                  "result" : "\(result)",
                  "version" : "9.8.7"
                }
                """)
        }

        // A release soaks on the macOS whose SDK it builds with, 27 here; no Mac on 26 is kept (ADR-0221).
        func records(of commit: String) throws {
            try record(of: commit)
        }

        // With the macOS 27.2 SDK, whatever macOS this Mac runs.
        func soakPassed() throws -> Outcome {
            try ReleaseNotesTests.release(
                "VERSION=9.8.7; sdk_version() { echo 27.2; }; soak_passed", in: folder, root: root,
                environment: Self.environment)
        }
    }

    static let noSoak = "docs/soak/9.8.7 has no committed passing soak of this commit's code"

    @Test func refusesAReleaseWithoutASoak() throws {
        let repository = try Repository()
        defer { repository.remove() }

        let outcome = try repository.soakPassed()

        #expect(outcome.status == 1 && outcome.error.contains(Self.noSoak), "\(outcome.error)")
        #expect(outcome.error.contains("scripts/release/release-soak.sh") && outcome.error.contains("ADR-0118"))
    }

    @Test func refusesAnUncommittedSoak() throws {
        let repository = try Repository()
        defer { repository.remove() }
        try repository.record(of: try repository.git("rev-parse", "HEAD"))

        let outcome = try repository.soakPassed()

        #expect(outcome.status == 1 && outcome.error.contains(Self.noSoak), "\(outcome.error)")
        #expect(outcome.error.contains("apple-m4-pro-macos-27.json is not committed"), "\(outcome.error)")
    }

    @Test(arguments: [
        ("failed", false, "release", true, "did not pass"), ("passed", true, "release", true, "partial"),
        ("passed", false, "installed", true, "installed app"),
        ("passed", false, "release", false, "a tree with changes in its code"),
    ])
    func refusesAFailedOrPartialSoak(result: String, partial: Bool, build: String, clean: Bool, reason: String)
        throws
    {
        let repository = try Repository()
        defer { repository.remove() }
        try repository.record(
            of: try repository.git("rev-parse", "HEAD"), result: result, partial: partial, build: build, clean: clean)
        try repository.commit("Its record")

        let outcome = try repository.soakPassed()

        #expect(outcome.status == 1 && outcome.error.contains(Self.noSoak), "\(outcome.error)")
        #expect(outcome.error.contains(reason), "\(outcome.error)")
    }

    @Test(arguments: ["Packages/OSMatesKit/Sources/A.swift", "scripts/build.sh"])
    func refusesASoakOfOtherCode(changed path: String) throws {
        let repository = try Repository()
        defer { repository.remove() }
        let soaked = try repository.git("rev-parse", "HEAD")
        try repository.write(path, "// changed after the soak\n")
        try repository.record(of: soaked)
        try repository.commit("A change and the record")

        let outcome = try repository.soakPassed()

        #expect(outcome.status == 1 && outcome.error.contains(Self.noSoak), "\(outcome.error)")
        #expect(outcome.error.contains("\(path) changed since"), "\(outcome.error)")
    }

    @Test func refusesASoakOfAnotherHistory() throws {
        let repository = try Repository()
        defer { repository.remove() }
        try repository.git("switch", "-q", "-c", "elsewhere")
        try repository.write("Packages/OSMatesKit/Package.swift", "// elsewhere\n")
        let elsewhere = try repository.commit("Another line of code")
        try repository.git("switch", "-q", "main")
        let unknown = String(repeating: "ab", count: 20)
        for commit in [elsewhere, unknown] {
            try repository.record(of: commit)
            try repository.commit("A record of \(commit)")

            let outcome = try repository.soakPassed()

            #expect(outcome.status == 1 && outcome.error.contains(Self.noSoak), "\(outcome.error)")
            #expect(outcome.error.contains("soaked \(commit), which is not in HEAD's history"), "\(outcome.error)")
        }
    }

    // A record from macOS 26 is neither needed nor enough for a release built with macOS 27's SDK (ADR-0221).
    @Test func refusesAReleaseWithoutASoakOnItsSDKsMacOS() throws {
        let repository = try Repository()
        defer { repository.remove() }
        try repository.record(of: try repository.git("rev-parse", "HEAD"), macOS: "26.7.3 (25H123)")
        try repository.commit("A record on macOS 26 alone")

        let outcome = try repository.soakPassed()

        #expect(outcome.status == 1, "\(outcome.error)")
        #expect(outcome.error.contains("\(Self.noSoak) on macOS 27:"), "\(outcome.error)")
        #expect(outcome.error.contains("ADR-0221"), "\(outcome.error)")
    }

    @Test func acceptsTheSoakedCommitAndItsRecord() throws {
        let repository = try Repository()
        defer { repository.remove() }
        let soaked = try repository.git("rev-parse", "HEAD")

        // Before its commit, the record is known to git once it is added.
        try repository.records(of: soaked)
        try repository.git("add", "docs/soak")
        #expect(try repository.soakPassed().status == 0)

        try repository.commit("The record")
        let committed = try repository.soakPassed()
        #expect(committed.status == 0, "\(committed.error)")

        // The release's pull request merged into main, which moved on in documents only.
        try repository.git("branch", "release")
        try repository.git("reset", "-q", "--hard", soaked)
        try repository.write("docs/notes.md", "elsewhere\n")
        try repository.commit("A document")
        try repository.git("merge", "-q", "--no-ff", "-m", "Merge the release", "release")
        let merged = try repository.soakPassed()
        #expect(merged.status == 0, "\(merged.error)")
    }

    // The soak never runs the release scripts.
    @Test func acceptsAFixToTheReleaseScriptsAfterTheSoak() throws {
        let repository = try Repository()
        defer { repository.remove() }
        try repository.records(of: try repository.git("rev-parse", "HEAD"))
        try repository.write("scripts/release/release.sh", "# fixed after the soak\n")
        try repository.commit("The record and a fix to the release scripts")

        let outcome = try repository.soakPassed()

        #expect(outcome.status == 0, "\(outcome.error)")
    }

    @Test func acceptsNotesWrittenAfterTheSoak() throws {
        let repository = try Repository()
        defer { repository.remove() }
        try repository.records(of: try repository.git("rev-parse", "HEAD"))
        try repository.write("docs/releases/9.8.7.md", "## Fixed\n\n- A thing.\n- Another.\n")
        try repository.commit("The record and the notes")

        let outcome = try repository.soakPassed()

        #expect(outcome.status == 0, "\(outcome.error)")
    }

    // A soak's record.json in a run folder, and scripts/release/release-soak.sh record of it, sourced, in a scratch root whose
    // MARKETING_VERSION is 9.8.7.
    static func recordsASoak(
        result: String = "passed", partial: Bool = false, clean: Bool = true, version: String = "9.8.7",
        chip: String = "apple-m4-pro", macOS: String? = "26.7.3 (25H123)"
    ) throws -> (outcome: Outcome, record: Data, target: Data?) {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let root = folder.appending(path: "root")
        for name in ["Configs", "run"] {
            try FileManager.default.createDirectory(
                at: folder.appending(path: name == "run" ? name : "root/\(name)"), withIntermediateDirectories: true)
        }
        try Data("MARKETING_VERSION = 9.8.7\n".utf8).write(to: root.appending(path: "Configs/Shared.xcconfig"))
        let record = Data(
            """
            {
              "chip" : "Apple M4 Pro",
              "chipSlug" : "\(chip)",
              "clean" : \(clean),\(macOS.map { "\n  \"macOS\" : \"\($0)\"," } ?? "")
              "partial" : \(partial),
              "result" : "\(result)",
              "version" : "\(version)"
            }
            """.utf8)
        try record.write(to: folder.appending(path: "run/record.json"))
        let outcome = try release(
            "record \"$OUT/run\"", in: folder, root: root, sourcing: "scripts/release/release-soak.sh")
        let major = macOS.map { String($0.prefix { $0 != "." }) } ?? "none"
        return (
            outcome, record, try? Data(contentsOf: root.appending(path: "docs/soak/9.8.7/\(chip)-macos-\(major).json"))
        )
    }

    @Test func recordsAPassedSoak() throws {
        let (outcome, record, target) = try Self.recordsASoak()

        #expect(outcome.status == 0, "\(outcome.error)")
        #expect(target == record)
    }

    @Test(arguments: [
        ("failed", false, true, "9.8.7", "apple-m4-pro", "the soak did not pass"),
        ("passed", true, true, "9.8.7", "apple-m4-pro", "some phases only"),
        ("passed", false, false, "9.8.7", "apple-m4-pro", "had changes in its code"),
        ("passed", false, true, "9.8.6", "apple-m4-pro", "the record is of OSMates 9.8.6"),
        ("passed", false, true, "9.8.7", "../../../x", "is no file name"),
    ])
    func refusesToRecordASoak(
        result: String, partial: Bool, clean: Bool, version: String, chip: String, reason: String
    ) throws {
        let (outcome, _, target) = try Self.recordsASoak(
            result: result, partial: partial, clean: clean, version: version, chip: chip)

        #expect(outcome.status == 1 && outcome.error.contains(reason), "\(outcome.error)")
        #expect(target == nil)
    }

    @Test func refusesToRecordASoakWithoutItsMacOS() throws {
        let (outcome, _, target) = try Self.recordsASoak(macOS: nil)

        #expect(outcome.status == 1 && outcome.error.contains("the record names no macOS"), "\(outcome.error)")
        #expect(target == nil)
    }

    @Test func refusesASignedWindowsAgent() throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }

        let outcome = try Self.release(
            "VERSION=9.8.7; preflight", in: folder,
            environment: Self.downloads.merging(["OSMATES_WINDOWS_AGENT": "/tmp/agent.exe"]) { $1 })

        #expect(outcome.status == 1 && outcome.error.contains("unset OSMATES_WINDOWS_AGENT"), "\(outcome.error)")
    }
}
