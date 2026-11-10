import Foundation
import OSMatesTesting
import Testing

// `make api-baseline` unpacks the last release's reference into .build/api-baseline (ADR-0130 point 11).
@Suite struct APIBaselineTests {
    static let repository = ReferenceVocabulary.repository(of: #filePath)
    static let baseline = repository.appending(path: ".build/api-baseline")

    static func fixture() throws -> (cli: [String: Any], mcp: [String: Any], api: [String: Any]) {
        let folder = try #require(
            Bundle.module.url(forResource: "Fixtures/reference/docs/reference", withExtension: nil))
        func read(_ name: String) throws -> [String: Any] {
            try #require(
                try JSONSerialization.jsonObject(with: Data(contentsOf: folder.appending(path: name))) as? [String: Any]
            )
        }
        return (try read("cli.json"), try read("mcp.json"), try read("api.json"))
    }

    static func reference(
        _ version: String, _ change: (inout [String: Any], inout [String: Any]) -> Void = { _, _ in }
    ) throws -> APIReference {
        var (cli, mcp, api) = try fixture()
        change(&cli, &mcp)
        return try APIReference(version: try #require(SemanticVersion(version)), cli: cli, mcp: mcp, api: api)
    }

    static func withoutTheMachineArgument(_ cli: inout [String: Any], _: inout [String: Any]) {
        guard var command = cli["command"] as? [String: Any],
            var info = (command["subcommands"] as? [[String: Any]])?[0]
        else { return }
        info["arguments"] = (info["arguments"] as? [[String: Any]])?.filter { $0["kind"] as? String != "positional" }
        command["subcommands"] = [info]
        cli["command"] = command
    }

    static func withAnotherTool(_: inout [String: Any], _ mcp: inout [String: Any]) {
        var tools = mcp["tools"] as? [[String: Any]] ?? []
        tools.append(["name": "vm_list", "profiles": ["full"], "taskSupport": "forbidden", "inputSchema": [:]])
        mcp["tools"] = tools
    }

    @Test func comparesWithTheLastRelease() throws {
        let current = try APIReference(root: Self.repository)
        let tag = (try? String(contentsOf: Self.baseline.appending(path: "tag"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let baseline =
            FileManager.default.fileExists(
                atPath: Self.baseline.appending(path: "docs/reference").path(percentEncoded: false))
            ? try APIReference(root: Self.baseline) : nil
        let verdict = APICompatibility.verdict(current: current, baseline: baseline, tag: tag ?? "the last release")
        for line in verdict.notices + verdict.errors {
            print(line)
        }
        #expect(verdict.errors.isEmpty, "\(verdict.errors)")
    }

    @Test func noBaselineOnlyNotices() throws {
        let verdict = APICompatibility.verdict(current: try Self.reference("0.1.0"), baseline: nil, tag: "")
        #expect(verdict.notices == ["::notice title=API::no release to compare with"] && verdict.errors.isEmpty)
    }

    @Test func zeroMajorOnlyNotices() throws {
        let verdict = APICompatibility.verdict(
            current: try Self.reference("0.3.0", Self.withoutTheMachineArgument),
            baseline: try Self.reference("0.2.0", Self.withAnotherTool), tag: "v0.2.0-beta.1")
        #expect(verdict.errors.isEmpty)
        #expect(verdict.notices.first == "::notice title=API::2 breaking, 0 additions, 0 other since v0.2.0-beta.1")
        #expect(verdict.changes.map(\.fact) == ["cli info <machine>", "mcp tool vm_list"])
    }

    @Test func aRemovedArgumentWaitsForTheNextMajor() throws {
        let baseline = try Self.reference("1.0.0")
        let minor = APICompatibility.verdict(
            current: try Self.reference("1.1.0", Self.withoutTheMachineArgument), baseline: baseline, tag: "v1.0.0")
        #expect(minor.errors == ["::error title=API::1 breaking changes since v1.0.0 need the next major, 2.0.0."])
        let major = APICompatibility.verdict(
            current: try Self.reference("2.0.0", Self.withoutTheMachineArgument), baseline: baseline, tag: "v1.0.0")
        #expect(major.errors.isEmpty)
    }

    @Test func anAddedToolNeedsAMinor() throws {
        let baseline = try Self.reference("1.0.0")
        let patch = APICompatibility.verdict(
            current: try Self.reference("1.0.1", Self.withAnotherTool), baseline: baseline, tag: "v1.0.0")
        #expect(patch.errors == ["::error title=API::1 additions since v1.0.0 need a minor release, not 1.0.1."])
        let minor = APICompatibility.verdict(
            current: try Self.reference("1.1.0", Self.withAnotherTool), baseline: baseline, tag: "v1.0.0")
        #expect(minor.errors.isEmpty)
        let same = APICompatibility.verdict(
            current: try Self.reference("1.0.0", Self.withAnotherTool), baseline: baseline, tag: "v1.0.0")
        #expect(same.errors.isEmpty)
        #expect(
            same.notices.last == "::notice title=API::the release with these additions needs at least a minor version")
    }

    @Test func aVersionBelowTheBaselineFails() throws {
        let verdict = APICompatibility.verdict(
            current: try Self.reference("0.9.0"), baseline: try Self.reference("1.0.0"), tag: "v1.0.0")
        #expect(verdict.errors == ["::error title=API::MARKETING_VERSION 0.9.0 is below 1.0.0, the version of v1.0.0."])
    }

    @Test func onePointZeroShipsNoPositionalKey() throws {
        let positional = { (_: inout [String: Any], mcp: inout [String: Any]) in
            var tools = mcp["tools"] as? [[String: Any]] ?? []
            tools[0]["inputSchema"] = ["type": "object", "properties": ["_0": ["type": "string"]]]
            mcp["tools"] = tools
        }
        #expect(
            APICompatibility.verdict(current: try Self.reference("1.0.0", positional), baseline: nil, tag: "").errors
                == ["::error title=API::mcp tool vm_info input._0 is a positional key, which 1.0.0 cannot ship with."])
        #expect(
            APICompatibility.verdict(current: try Self.reference("0.9.0", positional), baseline: nil, tag: "").errors
                .isEmpty)
    }

    // The committed reference, read as 1.0.0's, ships: no positional key in any schema (ADR-0169).
    @Test func theReferenceShipsAsOnePointZero() throws {
        let current = try APIReference(root: Self.repository, version: SemanticVersion(major: 1, minor: 0, patch: 0))
        #expect(current.positionalKeys.isEmpty, "\(current.positionalKeys)")
        #expect(APICompatibility.verdict(current: current, baseline: nil, tag: "").errors.isEmpty)
    }

    @Test func theFixtureReadsAsAReference() throws {
        let root = try #require(Bundle.module.url(forResource: "Fixtures/reference", withExtension: nil))
        let reference = try APIReference(root: root)
        #expect(reference.version == SemanticVersion(major: 1, minor: 0, patch: 0))
        #expect(reference.facts["cli info --json"] != nil && reference.facts["mcp tool vm_info input.vm"] != nil)
        #expect(reference.facts["error code noSuchMachine"] == .present)
        #expect(reference.facts["cli info form"] == .value("value"))
    }
}
