import Foundation
import OSMatesMCP
import Testing

// The Claude Code plugin's skill, which `osmates mcp` also serves: within its budget, naming only `osmates agent`
// commands and tools that exist (ADR-0143 point 11, ADR-0241).
@Suite(.timeLimit(.minutes(1))) struct SkillTests {
    static func skill() throws -> String {
        try String(
            contentsOf: ReferenceTests.repository.appending(path: "plugins/osmates/skills/osmates/SKILL.md"),
            encoding: .utf8)
    }

    @Test func keepsWithinItsBudget() throws {
        let skill = try Self.skill()
        let front = try #require(MCPSkill.frontmatter(of: skill), "front matter of one JSON value a line")
        let description = try #require(front["description"]?.stringValue)

        #expect(skill.utf8.count <= 4096)
        #expect(Set(front.keys) == ["name", "description", "allowed-tools"])
        #expect(description.count <= 512 && description.contains("use it when"))
        #expect(description.contains("`osmates agent`"))
        #expect(
            front["allowed-tools"] == ["Bash(osmates agent *)", "Read(~/Library/Caches/com.osmates.OSMates/agent/**)"])
    }

    // The copy `osmates mcp` serves is this file, byte for byte.
    @Test func isWhatTheServerServes() throws {
        let file = try Self.skill()
        #expect(Array(VirtualMachineToolbox.skillText.utf8) == Array(file.utf8))
        #expect(MCPSkill(path: "osmates", files: ["SKILL.md": file]) != nil)
    }

    @Test func namesCommandsAndToolsThatExist() throws {
        let text = try Self.skill()
        let agent = try #require(try ReferenceTests.cli().subcommands["agent"])
        var named = 0
        for match in text.matches(of: /osmates agent ([a-z-]+)(?: (read|write)\b)?/) {
            named += 1
            let command = try #require(agent.subcommands[String(match.1)], "osmates agent \(match.1)")
            if let sub = match.2 {
                #expect(command.subcommands[String(sub)] != nil, "osmates agent \(match.1) \(sub)")
            }
        }
        #expect(named >= 4)
        let tools = Set(VirtualMachineToolbox.allTools.map(\.name))
        for match in text.matches(of: /\b((?:vm|job|screen|control)_[a-z_]+|input_actions|type_text|element_action)\b/)
        {
            #expect(tools.contains(String(match.1)), "\(match.1)")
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
    @Test func namesNoOtherCommand() throws {
        let others = try Self.skill().matches(of: /osmates ([a-z][a-z-]*)/).map { String($0.1) }.filter {
            $0 != "agent"
        }
        #expect(others.isEmpty, "\(others)")
    }
}
