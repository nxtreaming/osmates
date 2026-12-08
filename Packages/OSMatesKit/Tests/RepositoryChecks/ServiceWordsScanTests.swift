import Foundation
import OSMatesTesting
import Testing

// ADR-0104 point 2: no string in the packages' sources names an OSMates command, flag or tool outside the surfaces
// that run them, the test support and the errors only an agent's session gets. A lexical scan: a literal that holds
// a command of the Mac or the guest is left to its allowlist, each of whose entries must still occur.
@Suite(.timeLimit(.minutes(1))) struct ServiceWordsScanTests {
    // The shared modules' package and the others' (ADR-0220).
    static let packages = ["Packages/OSMatesCore/Sources", "Packages/OSMatesKit/Sources"].map {
        ReferenceTests.repository.appending(path: $0)
    }
    static let skipped = [
        "OSMatesMCP", "OSMatesClients", "OSMatesTesting", "OSMatesIntegrationSupport", "OSMatesUnpackerProbe",
    ]
    // An agent's session's errors, and the words programs in a guest get, which no surface renders (ADR-0131); the
    // catalog that turns the trail's tool names into Activity's words, which shows only the words; the keys of a Mac's
    // report to its team, which are the account service's (ADR-0239).
    static let skippedFiles = [
        "AgentSessionWords.swift", "GuestHostWords.swift", "AuditActionWords.swift", "TeamMacReport+CodingKeys.swift",
    ]

    // Each string literal of a Swift file, multi-line ones joined, with its line; comments left out.
    static func literals(of text: String) -> [(line: Int, text: String)] {
        var found: [(Int, String)] = []
        var block: (line: Int, lines: [String])?
        for (index, raw) in text.components(separatedBy: "\n").enumerated() {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if var open = block {
                if line.hasPrefix("\"\"\"") {
                    found.append((open.line, open.lines.joined(separator: " ")))
                    block = nil
                } else {
                    open.lines.append(line)
                    block = open
                }
                continue
            }
            if line.hasPrefix("//") || !line.contains("\"") { continue }
            if line.hasSuffix("\"\"\"") {
                block = (index + 1, [])
                continue
            }
            for match in raw.matches(of: /"((?:[^"\\]|\\.)*)"/) {
                found.append((index + 1, String(match.1)))
            }
        }
        return found
    }

    @Test func noLiteralNamesAnOSMatesCommandFlagOrTool() throws {
        let vocabulary = try ReferenceVocabulary(repository: ReferenceTests.repository)
        var hostCommands = Set<String>()
        for sources in Self.packages {
            let files = try #require(FileManager.default.enumerator(atPath: sources.path)).compactMap { $0 as? String }
                .filter { $0.hasSuffix(".swift") }
                .filter { path in !Self.skipped.contains { path.hasPrefix($0 + "/") } }
                .filter { path in !Self.skippedFiles.contains { path.hasSuffix($0) } }
            #expect(files.count > 100, "\(sources.path)")
            for path in files {
                let text = try String(contentsOf: sources.appending(path: path), encoding: .utf8)
                for (line, literal) in Self.literals(of: text) {
                    hostCommands.formUnion(ReferenceVocabulary.hostCommands.filter { literal.contains($0) })
                    // A literal without a space is one argument of a program, not words a person reads.
                    let own = vocabulary.ownWords(in: literal).filter { word in
                        word == "`" ? literal.contains("`osmates") : !word.hasPrefix("--") || literal.contains(" ")
                    }
                    #expect(own.isEmpty, "\(path):\(line): \(own) in \(literal)")
                }
            }
        }
        #expect(hostCommands == Set(ReferenceVocabulary.hostCommands), "an allowlist entry no source holds goes")
    }
}
