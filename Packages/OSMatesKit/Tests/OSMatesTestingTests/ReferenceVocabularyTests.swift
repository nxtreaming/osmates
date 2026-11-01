import Foundation
import OSMatesTesting
import Testing

// What the integration suites' strict check reads of an argv from the repository's docs/reference (ADR-0130).
@Suite struct ReferenceVocabularyTests {
    static let repository = ReferenceVocabulary.repository(of: #filePath)
    let vocabulary: ReferenceVocabulary

    init() throws {
        vocabulary = try ReferenceVocabulary(repository: Self.repository)
    }

    @Test func anArgvRunsItsCommandOrItsDefaultSubcommand() {
        #expect(vocabulary.command(of: ["license", "--json"]) == ["license", "show"])
        #expect(vocabulary.command(of: ["audit", "--json"]) == ["audit", "show"])
        #expect(vocabulary.command(of: ["agents", "--json"]) == ["agents", "list"])
        #expect(vocabulary.command(of: ["vm", "exec", "dev", "--detach", "--json", "--", "true"]) == ["vm", "exec"])
        #expect(vocabulary.command(of: ["vm", "set", "--cpus", "2", "dev", "--json"]) == ["vm", "set"])
    }

    @Test func apiJSONGivesEachCommandsFormChecksAndAlternative() throws {
        let exec = try #require(vocabulary.jsonCommands[["vm", "exec"]])
        #expect(exec.output == "schemas/0/cli/vm/exec.json" && !exec.lines && !exec.checks)
        #expect(exec.alternative?.flag == "detach" && exec.alternative?.output == "schemas/0/cli/vm/exec.detach.json")
        #expect(vocabulary.jsonCommands[["diagnostics"]]?.alternative?.flag == "list")
        #expect(vocabulary.jsonCommands[["vm", "import"]]?.alternative?.flag == "check")
        #expect(vocabulary.jsonCommands[["vm", "events"]]?.lines == true)
        #expect(vocabulary.jsonCommands[["audit", "show"]]?.lines == true)
        #expect(vocabulary.jsonCommands[["vm", "resize"]]?.checks == true)
        #expect(vocabulary.jsonCommands[["audit", "verify"]]?.checks == true)
        #expect(vocabulary.cliError == "schemas/0/cli/error.json")
    }

    @Test func everySchemaAPIJSONNamesOpens() throws {
        let api = try JSONSerialization.jsonObject(
            with: Data(contentsOf: Self.repository.appending(path: "docs/reference/api.json")))
        let paths = Self.schemaPaths(in: api)
        let declared = vocabulary.jsonCommands.values.flatMap {
            [$0.output] + [$0.alternative?.output].compactMap(\.self)
        }
        #expect(Set(declared).isSubset(of: paths) && paths.contains("schemas/0/mcp/error.json"))
        for path in paths.sorted() {
            _ = try vocabulary.schema(at: path)
        }
    }

    static func schemaPaths(in value: Any) -> Set<String> {
        switch value {
        case let object as [String: Any]: object.values.reduce(into: []) { $0.formUnion(schemaPaths(in: $1)) }
        case let array as [Any]: array.reduce(into: []) { $0.formUnion(schemaPaths(in: $1)) }
        case let text as String where text.hasPrefix("schemas/"): [text]
        default: []
        }
    }
}
