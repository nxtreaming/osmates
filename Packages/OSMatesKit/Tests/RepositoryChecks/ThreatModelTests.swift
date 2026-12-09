import Foundation
import Testing

// docs/threat-model.md against the fuzz corpus: the scope and every trust boundary have their sections, every parser
// a target with a corpus or a reason, and every corpus a row (ADR-0103).
@Suite(.timeLimit(.minutes(1))) struct ThreatModelTests {
    static let repository = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static let swiftCorpus = repository.appending(path: "Packages/OSMatesKit/Fuzz", directoryHint: .isDirectory)
    static let agentFuzz = repository.appending(path: "osmates-agent/fuzz", directoryHint: .isDirectory)

    static let boundaries = [
        "Guest to the worker's device models", "The render server to the worker", "Guest agent to the host",
        "Guest files and disks on the Mac",
        "Network to the worker", "Downloaded images and signatures", "Images and discs the person hands over",
        "The machine's security key", "USB devices the person gives OSMates",
        "MCP clients and agents' commands to osmatesd", "The person's own agent to the app",
        "The setup assistant's model to the creator", "Other computers to `osmates-remoted` on This Network",
        "Browsers in the tailnet to `osmates-remoted`", "The internet to `osmates-remoted` through the Funnel",
        "`osmates-remoted` to the app and the command line",
        "Local programs to `osmates-remoted` over HTTP", "The organization's managed preferences",
        "The account service to `osmatesd`", "`osmatesd` to the team, through the account service",
        "Other local users and processes", "Launchers to `osmatesd` and the worker", "Inside the guest",
        "Guest programs to the guest agent", "Guest text to people and models",
    ]

    static let escape = "In scope: an agent escaping its guest"
    static let covertChannel = "Out of scope: a covert channel between cooperating guests"

    let lines: [String]

    init() throws {
        let text = try String(contentsOf: Self.repository.appending(path: "docs/threat-model.md"), encoding: .utf8)
        lines = text.components(separatedBy: "\n")
    }

    // The lines of the `## <title>` section, up to the next `## `.
    func section(_ title: String) -> [String] {
        guard let start = lines.firstIndex(of: "## \(title)") else { return [] }
        let rest = lines[(start + 1)...]
        return Array(rest.prefix { !$0.hasPrefix("## ") })
    }

    func subsection(_ title: String, in heading: String) -> [String] {
        let body = section(heading)
        guard let start = body.firstIndex(of: "### \(title)") else { return [] }
        return Array(body[(start + 1)...].prefix { !$0.hasPrefix("### ") })
    }

    // The Target cell of each data row of the Parsers table.
    var targets: [String] {
        section("Parsers").filter { $0.hasPrefix("|") }.dropFirst(2).compactMap { row in
            row.split(separator: "|", omittingEmptySubsequences: false).dropLast().last
                .map { $0.trimmingCharacters(in: .whitespaces) }
        }
    }

    var targetNames: [String] {
        targets.compactMap { cell in
            guard cell.hasPrefix("`"), cell.hasSuffix("`"), cell.count > 2 else { return nil }
            return String(cell.dropFirst().dropLast())
        }
    }

    static func files(in folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { !$0.hasPrefix(".") }
            .sorted()
    }

    static func hasRegularFile(in folder: URL) -> Bool {
        files(in: folder).contains { name in
            (try? folder.appending(path: name).resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }
    }

    @Test func statesWhatIsInAndOutOfScope() {
        let headings = section("Scope").filter { $0.hasPrefix("### ") }.map { String($0.dropFirst(4)) }
        #expect(headings == [Self.escape, Self.covertChannel])
        #expect(subsection(Self.covertChannel, in: "Scope").contains { $0.contains("CPU's caches") })
    }

    @Test func anEscapeNamesItsDefencesAndWhatIsLeft() {
        let escape = subsection(Self.escape, in: "Scope")
        for label in ["Paths", "Process separation", "Sandbox", "Validation", "Fuzzing", "Not defended"] {
            #expect(escape.contains { $0.hasPrefix("- \(label):") }, "\(label)")
        }
        let text = escape.joined(separator: "\n")
        for link in [
            "](#guest-to-the-workers-device-models)", "](#guest-agent-to-the-host)", "](#parsers)",
            "](adr/0103-fuzzing-parsers-of-untrusted-data.md)",
        ] {
            #expect(text.contains(link), "\(link)")
        }
    }

    @Test func namesEveryTrustBoundary() {
        let headings = section("Trust boundaries").filter { $0.hasPrefix("### ") }.map { String($0.dropFirst(4)) }
        #expect(headings == Self.boundaries)
    }

    @Test func everyParserHasATargetOrAReason() {
        #expect(targets.count > 10)
        for cell in targets {
            let isTarget = cell.wholeMatch(of: /`[a-z0-9_-]+`/) != nil
            let isReason = cell.hasPrefix("none: ") && cell.count > "none: ".count
            #expect(isTarget || isReason, "\(cell)")
        }
    }

    @Test func everyTargetHasACorpus() {
        for name in targetNames {
            if name.hasPrefix("agent_") {
                #expect(Self.hasRegularFile(in: Self.agentFuzz.appending(path: "corpus/\(name)")), "\(name)")
                #expect(
                    FileManager.default.fileExists(
                        atPath: Self.agentFuzz.appending(path: "fuzz_targets/\(name).rs").path),
                    "\(name)")
            } else {
                #expect(Self.hasRegularFile(in: Self.swiftCorpus.appending(path: name)), "\(name)")
            }
        }
    }

    @Test func everyCorpusHasARow() {
        let named = Set(targetNames)
        let folders = Self.files(in: Self.swiftCorpus) + Self.files(in: Self.agentFuzz.appending(path: "corpus"))
        let agentTargets = Self.files(in: Self.agentFuzz.appending(path: "fuzz_targets")).map {
            String($0.dropLast(".rs".count))
        }
        #expect(!folders.isEmpty)
        for name in folders + agentTargets {
            #expect(named.contains(name), "\(name) has no row in the Parsers table")
        }
    }

    // The fuzzed parsers belong in the coverage table (ADR-0103).
    @Test func notYetFuzzedListsNoFuzzedParser() {
        #expect(
            !section("Not yet fuzzed").contains { line in
                targetNames.contains { name in line.contains("`\(name)`") }
            })
    }

    @Test func notYetFuzzedNamesItsItem() {
        let bullets = section("Not yet fuzzed").filter { $0.hasPrefix("- ") }
        #expect(!bullets.isEmpty)
        for bullet in bullets {
            #expect(bullet.prefixMatch(of: /- \*\*[A-Za-z][^*\n]*\*\*: \S/) != nil, "\(bullet)")
        }
    }

    // Programs in the guest reach the agent through `osmates-agent host`, whose request parser has a row (ADR-0131).
    @Test func namesTheGuestProgramsBoundaryAndItsParser() {
        #expect(section("Trust boundaries").contains("### Guest programs to the guest agent"))
        #expect(
            section("Parsers").contains {
                $0.contains("`osmates-agent/src/host_request.rs`") && $0.contains("`agent_host_request`")
            })
    }
}
