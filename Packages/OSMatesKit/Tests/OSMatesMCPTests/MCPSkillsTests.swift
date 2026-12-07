import CryptoKit
import Foundation
import OSMatesTesting
import Testing

@testable import OSMatesMCP

// The MCP skills extension: a client that takes skills gets the plugin's skill, and checks what it reads against the
// listing as a host does; one that does not sees nothing new (ADR-0241).
@Suite(.timeLimit(.minutes(1))) struct MCPSkillsTests {
    static let skills = "io.modelcontextprotocol/skills"
    static let uri = "skill://osmates/SKILL.md"

    // Claude Code declares the extension on skills/list and skills/get alone.
    static let skillsMeta: JSONValue = [
        "io.modelcontextprotocol/protocolVersion": "2026-07-28",
        "io.modelcontextprotocol/clientCapabilities": ["extensions": [skills: [:]]],
    ]

    static func sha256(_ text: String) -> String {
        "sha256:" + SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    @Test func discoverDeclaresTheExtensionBesideResources() async throws {
        let result = try #require(try await Harness().modern(1, "server/discover")["result"])

        #expect(result["capabilities"]?["extensions"]?[Self.skills] == [:])
        #expect(result["capabilities"]?["resources"] != nil)
        #expect(result["capabilities"]?["extensions"]?["io.modelcontextprotocol/tasks"] != nil)
    }

    @Test func listsTheSkillAndItsFileAsAHostChecksThem() async throws {
        let harness = Harness()
        let listed = try #require(try await harness.modern(1, "skills/list", meta: Self.skillsMeta)["result"])
        let entry = try #require(listed["skills"]?.arrayValue?.first)
        #expect(listed["skills"]?.arrayValue?.count == 1)
        #expect(listed["resultType"] == "complete" && listed["ttlMs"] == 0 && listed["cacheScope"] == "public")
        #expect(entry["uri"] == .string(Self.uri))
        #expect(entry["frontmatter"]?["name"] == "osmates")
        #expect(
            entry["frontmatter"]?["allowed-tools"] == [
                "Bash(osmates agent *)", "Read(~/Library/Caches/com.osmates.OSMates/agent/**)",
            ])
        let manifest = try #require(entry["resources"]?.arrayValue)
        #expect(manifest.map { $0["uri"] } == [.string(Self.uri)])

        // A host reads SKILL.md, then checks its size, digest and front matter against the entry.
        let read = try #require(
            try await harness.modern(2, "resources/read", ["uri": .string(Self.uri)], meta: Self.skillsMeta)["result"])
        let contents = try #require(read["contents"]?.arrayValue?.first)
        let text = try #require(contents["text"]?.stringValue)
        #expect(contents["mimeType"] == "text/markdown" && contents["uri"] == .string(Self.uri))
        #expect(read["cacheScope"] == "public")
        #expect(text == VirtualMachineToolbox.skillText)
        #expect(manifest[0]["size"]?.intValue == text.utf8.count)
        #expect(manifest[0]["digest"] == .string(Self.sha256(text)))
        #expect(MCPSkill.frontmatter(of: text).map(JSONValue.object) == entry["frontmatter"])
    }

    @Test func getsTheSkillByItsURIAndRefusesAnother() async throws {
        let harness = Harness()
        let listed = try await harness.modern(1, "skills/list", meta: Self.skillsMeta)
        let got = try await harness.modern(2, "skills/get", ["uri": .string(Self.uri)], meta: Self.skillsMeta)
        let unknown = try await harness.modern(
            3, "skills/get", ["uri": "skill://osmates-guide/SKILL.md"], meta: Self.skillsMeta)
        let missing = try await harness.modern(4, "skills/get", meta: Self.skillsMeta)
        let file = try await harness.modern(5, "resources/read", ["uri": "skill://osmates/notes.md"])

        #expect(got["result"]?["skill"] == listed["result"]?["skills"]?.arrayValue?.first)
        #expect(got["result"]?["resultType"] == "complete" && got["result"]?["cacheScope"] == "public")
        #expect(unknown["error"]?["code"] == -32602)
        #expect(unknown["error"]?["data"]?["uri"] == "skill://osmates-guide/SKILL.md")
        #expect(missing["error"]?["code"] == -32602)
        #expect(file["error"]?["code"] == -32602)
    }

    // The specification's own requests carry empty capabilities after the server declared the extension.
    @Test func answersAModernClientThatDeclaresNothing() async throws {
        let harness = Harness()
        let listed = try await harness.modern(1, "skills/list")
        let read = try await harness.modern(2, "resources/read", ["uri": .string(Self.uri)])

        #expect(listed["result"]?["skills"]?.arrayValue?.count == 1)
        #expect(read["result"]?["contents"]?.arrayValue?.first?["text"] == .string(VirtualMachineToolbox.skillText))
    }

    @Test func aLegacyClientThatDidNotAskGetsNoSkill() async throws {
        let harness = Harness()
        let initialize = try await harness.request(
            1, "initialize", ["protocolVersion": "2025-11-25", "capabilities": [:], "clientInfo": ["name": "older"]])
        let listed = try await harness.request(2, "skills/list")
        let got = try await harness.request(3, "skills/get", ["uri": .string(Self.uri)])
        let read = try await harness.request(4, "resources/read", ["uri": .string(Self.uri)])
        let resources = try await harness.request(5, "resources/list")

        #expect(initialize["result"]?["capabilities"]?["extensions"] == nil)
        #expect(listed["error"]?["code"] == -32601)
        #expect(got["error"]?["code"] == -32601)
        #expect(read["error"]?["code"] == -32602)
        let uris = try #require(resources["result"]?["resources"]?.arrayValue).compactMap { $0["uri"]?.stringValue }
        #expect(!uris.contains { $0.hasPrefix("skill://") })
    }

    @Test func aLegacyClientThatAskedGetsTheSkill() async throws {
        let harness = Harness()
        let initialize = try await harness.request(
            1, "initialize",
            [
                "protocolVersion": "2025-06-18", "capabilities": ["extensions": [Self.skills: [:]]],
                "clientInfo": ["name": "newer"],
            ])
        let listed = try await harness.request(2, "skills/list")
        let read = try await harness.request(3, "resources/read", ["uri": .string(Self.uri)])

        #expect(initialize["result"]?["capabilities"]?["extensions"]?[Self.skills] == [:])
        #expect(listed["result"]?["skills"]?.arrayValue?.first?["uri"] == .string(Self.uri))
        #expect(listed["result"]?["resultType"] == nil)
        #expect(read["result"]?["contents"]?.arrayValue?.first?["text"] == .string(VirtualMachineToolbox.skillText))
    }

    // tools/list, the instructions and the templates are the same bytes whether the client takes skills or not.
    @Test func whatElseAClientListsDoesNotChange() async throws {
        let plain = Harness()
        let asking = Harness()
        for (index, method) in ["tools/list", "resources/templates/list", "resources/list"].enumerated() {
            let without = try MCPStaticSurfaceTests.line(try await plain.modern(index + 1, method))
            let with = try MCPStaticSurfaceTests.line(try await asking.modern(index + 1, method, meta: Self.skillsMeta))
            #expect(without == with, "\(method)")
        }
        let discover = try #require(try await asking.modern(9, "server/discover", meta: Self.skillsMeta)["result"])
        let bare = try #require(try await plain.modern(9, "server/discover")["result"])
        #expect(discover == bare)
    }

    // A server whose toolbox has no skill declares none and answers skills/list as a method it does not know.
    @Test func aToolboxWithoutSkillsDeclaresNone() async throws {
        let harness = Harness(wrap: { ScriptedToolbox(base: $0) })
        let discover = try await harness.modern(1, "server/discover", meta: Self.skillsMeta)
        let listed = try await harness.modern(2, "skills/list", meta: Self.skillsMeta)

        #expect(discover["result"]?["capabilities"]?["extensions"]?[Self.skills] == nil)
        #expect(listed["error"]?["code"] == -32601)
    }

    @Test(arguments: [
        "---\nname: osmates\ndescription: \"A.\"\n---\n",
        "---\nname: \"osmates\"\n---\n",
        "---\nname: \"other\"\ndescription: \"A.\"\n---\n",
        "---\nname: \"osmates\"\nname: \"osmates\"\ndescription: \"A.\"\n---\n",
        "---\nname: \"osmates\"\ndescription: \"A.\"\nallowed-tools:\n  - Bash(ls)\n---\n",
        "---\nname: \"osmates\"\ndescription: \"A.\"\n",
        "name: \"osmates\"\ndescription: \"A.\"\n",
    ])
    func refusesFrontMatterYAMLCouldReadOtherwise(_ text: String) {
        #expect(MCPSkill(path: "osmates", files: ["SKILL.md": text]) == nil)
    }

    @Test func readsFrontMatterOfJSONValues() throws {
        let text =
            "---\nname: \"osmates\"\ndescription: \"Drive: machines.\"\nallowed-tools: [\"Bash(ls)\"]\n---\nBody\n"
        let skill = try #require(MCPSkill(path: "tools/osmates", files: ["SKILL.md": text, "notes/a.txt": "A"]))

        #expect(
            skill.frontmatter == ["name": "osmates", "description": "Drive: machines.", "allowed-tools": ["Bash(ls)"]])
        #expect(skill.uri == "skill://tools/osmates/SKILL.md")
        #expect(
            skill.entry["resources"]?.arrayValue?.compactMap { $0["uri"]?.stringValue } == [
                "skill://tools/osmates/SKILL.md", "skill://tools/osmates/notes/a.txt",
            ])
        let notes = try #require(skill.contents(of: "skill://tools/osmates/notes/a.txt"))
        #expect(notes.json == ["uri": "skill://tools/osmates/notes/a.txt", "mimeType": "text/plain", "text": "A"])
    }
}
