import Foundation
import OSMatesMCP
import Testing

// The Claude Code plugin's skill and the AGENTS.md snippet in docs/guide/agents.md: within the skill's budget, naming
// only `osmates agent` commands and tools that exist (ADR-0143 point 11).
@Suite(.timeLimit(.minutes(1))) struct SkillTests {
    static func skill() throws -> String {
        try String(
            contentsOf: GuideTests.repository.appending(path: "plugins/osmates/skills/osmates/SKILL.md"),
            encoding: .utf8)
    }

    // The fenced Markdown block of agents.md, which a person copies into their AGENTS.md.
    static func snippet() throws -> String {
        let guide = try String(
            contentsOf: GuideTests.repository.appending(path: "docs/guide/agents.md"), encoding: .utf8)
        let lines = guide.components(separatedBy: "\n").drop { $0 != "```markdown" }.dropFirst()
        let block = lines.prefix { $0 != "```" }
        #expect(!block.isEmpty, "agents.md has the AGENTS.md snippet in a markdown block")
        return block.joined(separator: "\n")
    }

    static func frontMatter(_ text: String) -> [String] {
        Array(text.components(separatedBy: "\n").dropFirst().prefix { $0 != "---" })
    }

    @Test func keepsWithinItsBudget() throws {
        let skill = try Self.skill()
        let front = Self.frontMatter(skill)
        let description = try #require(front.first { $0.hasPrefix("description: ") })
            .dropFirst("description: ".count).trimmingCharacters(in: CharacterSet(charactersIn: "\""))

        #expect(skill.utf8.count <= 4096)
        #expect(description.count <= 512 && description.contains("use it when"))
        #expect(description.contains("`osmates agent`"))
        let allowed = front.drop { $0 != "allowed-tools:" }.dropFirst().prefix { $0.hasPrefix("  - ") }
        #expect(
            allowed.map { String($0.dropFirst(4)) } == [
                "Bash(osmates agent *)", "Read(~/Library/Caches/com.osmates.OSMates/agent/**)",
            ])
    }

    @Test(arguments: ["SKILL.md", "agents.md"]) func namesCommandsAndToolsThatExist(_ source: String) throws {
        let text = source == "SKILL.md" ? try Self.skill() : try Self.snippet()
        let agent = try #require(try GuideTests.cli().subcommands["agent"])
        var named = 0
        for match in text.matches(of: /osmates agent ([a-z-]+)(?: (read|write)\b)?/) {
            named += 1
            let command = try #require(agent.subcommands[String(match.1)], "\(source): osmates agent \(match.1)")
            if let sub = match.2 {
                #expect(command.subcommands[String(sub)] != nil, "\(source): osmates agent \(match.1) \(sub)")
            }
        }
        #expect(named >= 4, "\(source)")
        let tools = Set(VirtualMachineToolbox.allTools.map(\.name))
        for match in text.matches(of: /\b((?:vm|job|screen|control)_[a-z_]+|input_actions|type_text|element_action)\b/)
        {
            #expect(tools.contains(String(match.1)), "\(source): \(match.1)")
        }
    }

    // As the server's instructions say it (ADR-0143 points 11 and 14).
    @Test func saysHowToDriveADesktop() throws {
        let skill = try Self.skill()
        let screen = try #require(skill.firstRange(of: "## The screen\n\n1. Read the controls first."))
        let elements = try #require(skill.firstRange(of: "osmates agent elements dev --mode interactive"))
        let drag = try #require(skill.firstRange(of: "osmates agent drag dev"))
        #expect(screen.lowerBound < elements.lowerBound && elements.lowerBound < drag.lowerBound)
        // A sentence may wrap anywhere in the Markdown.
        let text = skill.replacing(/\n +/, with: " ")
        #expect(
            text.contains(
                "Drag and drop, drawing on a canvas and scrolling a very long list need the pointer, then a "
                    + "screenshot to check"))
        #expect(text.contains("Type with `osmates agent type dev"))
        #expect(text.contains("Never type or click in the machine's window on this Mac with a computer-use tool"))
        #expect(text.contains("the shifted `?`, `>` and `_`"))
        #expect(text.contains("Output that says `Unverified` means the input may not have landed"))
    }

    // The rest of `osmates` is the person's.
    @Test(arguments: ["SKILL.md", "agents.md"]) func namesNoOtherCommand(_ source: String) throws {
        let text = source == "SKILL.md" ? try Self.skill() : try Self.snippet()
        let others = text.matches(of: /osmates ([a-z][a-z-]*)/).map { String($0.1) }.filter { $0 != "agent" }
        #expect(others.isEmpty, "\(source): \(others)")
    }
}
