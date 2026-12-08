import Foundation
import OSMatesDomain
import OSMatesMCP
import OSMatesTesting
import Testing

// What clients and model APIs reject in tool schemas (ADR-0036), collected from the rules of the Claude API, Amazon
// Bedrock, Gemini and OpenAI and from schemas they turned down:
// - the Claude API and OpenAI refuse a root that is not an object, or with anyOf, oneOf, allOf, not or enum;
// - Gemini wants one string type on every node, and enum only on strings;
// - Codex keeps a schema whole only under 5,000 bytes, and names must fit ^[a-zA-Z0-9_-]{1,64}$;
// - Claude Code cuts the instructions and a description it loads up front at 4,096 characters;
// - OpenAI's Chat Completions refuses a function description over 1,024 characters, and VS Code cuts a parameter's
//   there;
// - Codex budgets its Agent Plugins' MCP tools at 8,000 bytes a tool and 64,000 in all, and asks servers to keep the
//   instructions' first 512 characters self-contained (ADR-0120).
// Characters are UTF-16 code units, as those clients count them.
enum ToolSchemaRules {
    static let types: Set<String> = ["object", "array", "string", "number", "integer", "boolean"]
    static let forbidden = ["anyOf", "oneOf", "allOf", "not", "const", "if", "then", "else", "$ref", "$defs"]
    static let maximumSize = 5000
    static let maximumDescription = 1024
    static let maximumInstructions = 4096
    static let maximumOpening = 512
    static let maximumTool = 8000
    static let maximumListing = 64_000

    static func violations(of tool: MCPTool) -> [String] {
        var found: [String] = []
        if tool.name.isEmpty || tool.name.count > 64
            || !tool.name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") })
        {
            found.append("the name \(tool.name) does not fit ^[a-zA-Z0-9_-]{1,64}$")
        }
        if tool.description.isEmpty || tool.description.utf16.count > maximumDescription {
            found.append("the description has \(tool.description.utf16.count) characters")
        }
        found += root(tool.inputSchema, "inputSchema")
        if let size = try? JSONEncoder().encode(tool.inputSchema).count, size >= maximumSize {
            found.append("inputSchema is \(size) bytes")
        }
        return found
    }

    private static func root(_ schema: JSONValue, _ path: String) -> [String] {
        var found: [String] = []
        if schema["type"] != "object" { found.append("\(path) is not an object") }
        if schema["enum"] != nil { found.append("\(path) has enum at its root") }
        return found + node(schema, path)
    }

    private static func node(_ schema: JSONValue, _ path: String) -> [String] {
        guard let members = schema.objectValue else { return ["\(path) is not a schema"] }
        var found: [String] = []
        guard let type = members["type"]?.stringValue, types.contains(type) else {
            return ["\(path) has no single type"]
        }
        if let text = members["description"]?.stringValue, text.utf16.count > maximumDescription {
            found.append("\(path) has a description of \(text.utf16.count) characters")
        }
        for keyword in forbidden where members[keyword] != nil {
            found.append("\(path) uses \(keyword)")
        }
        if let values = members["enum"] {
            if type != "string" || values.arrayValue?.isEmpty != false
                || values.arrayValue?.allSatisfy({ $0.stringValue != nil }) != true
            {
                found.append("\(path) has an enum that is not a list of strings")
            }
        }
        switch type {
        case "object":
            guard let properties = members["properties"]?.objectValue else {
                return found + ["\(path) has no properties"]
            }
            for (name, property) in properties {
                found += node(property, "\(path).\(name)")
            }
            for name in members["required"]?.arrayValue?.compactMap(\.stringValue) ?? [] where properties[name] == nil {
                found.append("\(path) requires \(name), which it does not define")
            }
            if let additional = members["additionalProperties"], additional.boolValue == nil {
                found.append("\(path) has a schema for additional properties")
            }
        case "array":
            guard let items = members["items"] else { return found + ["\(path) has no items"] }
            found += node(items, "\(path)[]")
        default:
            break
        }
        return found
    }
}

// A screen_elements read's ceiling in each lean mode: the largest read recorded from a real window and a fifth more,
// rounded up to a KiB, in bytes of the larger of its text and its structured content (ADR-0142 point 10). A full read
// is held at GuestMarkup's 32 KiB already.
enum ElementReadRules {
    static let interactive = 24_576
    static let skeleton = 11_264
    static let changes = 21_504

    static func ceiling(of mode: AccessibilityReadMode) -> Int? {
        switch mode {
        case .full: nil
        case .interactive: interactive
        case .skeleton: skeleton
        }
    }
}

@Suite struct ToolSchemaTests {
    @Test(arguments: VirtualMachineToolbox.allTools.map(\.name))
    func everyClientTakesTheTool(_ name: String) throws {
        let tool = try #require(VirtualMachineToolbox.allTools.first { $0.name == name })

        #expect(ToolSchemaRules.violations(of: tool) == [])
    }

    // ToolOutputs holds the output schemas; tools/list stays within ADR-0120's budget without them (ADR-0130).
    @Test(.timeLimit(.minutes(1)), arguments: AgentProfile.allCases)
    func outputSchemasStayOutOfToolsList(_ profile: AgentProfile) async throws {
        let modern = Harness(profile: profile, instructions: VirtualMachineToolbox.instructions)
        let legacy = Harness(profile: profile, instructions: VirtualMachineToolbox.instructions)
        try await legacy.initializeLegacy("2025-11-25")
        for listing in [try await modern.modern(1, "tools/list"), try await legacy.request(2, "tools/list")] {
            let tools = try #require(listing["result"]?["tools"]?.arrayValue)
            #expect(!tools.isEmpty)
            for tool in tools {
                #expect(tool["outputSchema"] == nil, "\(tool["name"]?.stringValue ?? "")")
            }
        }
    }

    @Test func vmStopTakesForce() throws {
        let stop = try #require(VirtualMachineToolbox.allTools.first { $0.name == "vm_stop" })

        #expect(stop.inputSchema["properties"]?["force"]?["type"] == "boolean")
        #expect(stop.inputSchema["required"] == ["vm"])
    }

    // A running Windows machine on a disk that may stall it is snapshotted or cloned only with force (ADR-0053).
    @Test func vmSnapshotAndVMCloneTakeForce() throws {
        for name in ["vm_snapshot", "vm_clone"] {
            let tool = try #require(VirtualMachineToolbox.allTools.first { $0.name == name })
            #expect(tool.inputSchema["properties"]?["force"]?["type"] == "boolean", "\(name)")
        }
    }

    // A disk image by URL takes its checksum, and user-data is text of at most what the seed takes (ADR-0090).
    @Test func vmCreateTakesAChecksumAndUserData() throws {
        let create = try #require(VirtualMachineToolbox.allTools.first { $0.name == "vm_create" })
        let properties = create.inputSchema["properties"]
        #expect(properties?["checksum"]?["type"] == "string")
        #expect(properties?["user_data"]?["type"] == "string")
        #expect(properties?["user_data"]?["maxLength"] == .number(Double(GuestUserData.maximumSize)))
    }

    @Test func everyToolWithAnImageTakesItsSizeAndFormat() throws {
        for name in ["screen_capture", "screen_wait", "input_actions", "vm_read_clipboard"] {
            let properties = try #require(VirtualMachineToolbox.allTools.first { $0.name == name }).inputSchema[
                "properties"]
            #expect(properties?["max_long_edge"]?["type"] == "integer", "\(name)")
            #expect(properties?["format"]?["type"] == "string", "\(name)")
        }
    }

    // Each tool's operations are what a profile lists it by and what osmatesd holds its session to; one kind a tool,
    // two for vm_run (ADR-0077, ADR-0120).
    @Test func everyToolDeclaresItsOperations() {
        let names = Set(VirtualMachineToolbox.allTools.map(\.name))
        #expect(Set(VirtualMachineToolbox.operations.keys) == names)
        #expect(VirtualMachineToolbox.operations.values.allSatisfy { !$0.isEmpty })
        #expect(VirtualMachineToolbox.operations.filter { $0.value.count > 1 }.keys.sorted() == ["vm_run"])
        #expect(VirtualMachineToolbox.operations["vm_run"] == [.run, .copy])
    }

    @Test func theControlToolsAreThere() throws {
        for name in ["control_acquire", "control_release"] {
            let tool = try #require(VirtualMachineToolbox.allTools.first { $0.name == name })
            #expect(tool.annotations["readOnlyHint"] == false && tool.annotations["destructiveHint"] == false)
            #expect(VirtualMachineToolbox.allows(.operator, name) && !VirtualMachineToolbox.allows(.readOnly, name))
        }
    }

    @Test func toolNamesAreUnique() {
        let names = VirtualMachineToolbox.allTools.map(\.name)

        #expect(Set(names).count == names.count)
    }

    // Apple's image changes size with each release, and the estimate carries the number (ADR-0047 point 9). The skill
    // names `osmates agent` commands, which SkillTests hold (ADR-0143).
    @Test func vmCreateGivesNoMacOSDownloadSize() throws {
        let create = try #require(VirtualMachineToolbox.allTools.first { $0.name == "vm_create" })

        let sentences = MacOSDownloadWording.sentences(in: create.description)
        #expect(!sentences.isEmpty)
        for sentence in sentences {
            #expect(!MacOSDownloadWording.givesASize(sentence), "\(sentence)")
        }
    }

    // Both element tools name each system's source, and leave macOS's request to the person (ADR-0081, ADR-0146).
    @Test func theElementToolsNameAllThreeSystems() throws {
        let tools = VirtualMachineToolbox.allTools
        let read = try #require(tools.first { $0.name == "screen_elements" })
        let act = try #require(tools.first { $0.name == "element_action" })

        for tool in [read, act] {
            #expect(
                tool.description.contains(
                    "through UI Automation in Windows, AX in macOS and AT-SPI on a Linux desktop"),
                "\(tool.name)")
        }
        #expect(read.description.contains("macOS asks a person once to allow OSMates Agent"))
        #expect(read.description.contains("do not click or type into it"))
        #expect(read.description.contains("GTK 4 and some Wayland desktops lack boxes"))
        #expect(!read.description.contains("do not have it"))
        #expect(
            VirtualMachineToolbox.instructions.contains(
                "in Windows, macOS and a Linux desktop, screen_elements lists the controls"))
    }

    // A frame id is a string an agent copies whole, and input_actions names the screenshot it reads (ADR-0108).
    @Test func theFrameIdIsAString() throws {
        let tools = VirtualMachineToolbox.allTools
        let input = try #require(tools.first { $0.name == "input_actions" })
        let wait = try #require(tools.first { $0.name == "screen_wait" })

        #expect(input.inputSchema["properties"]?["frame_id"]?["type"] == "string")
        #expect(wait.inputSchema["properties"]?["since_frame"]?["type"] == "string")
        #expect(input.description.contains("Pass the frameId of the coordinates' screenshot as frame_id"))
        #expect(
            VirtualMachineToolbox.instructions.contains("pass as frame_id the frameId of the screenshot they come from")
        )
    }

    @Test func theInstructionsFitInClaudeCode() {
        #expect(VirtualMachineToolbox.instructions.utf16.count <= ToolSchemaRules.maximumInstructions)
    }

    // The first sentence says what the server does and when to use it, within the 512 characters Codex asks servers to
    // keep self-contained (ADR-0120).
    @Test func theInstructionsOpenWithWhatAndWhen() throws {
        let instructions = VirtualMachineToolbox.instructions
        let end = try #require(instructions.firstRange(of: ". "))
        let opening = instructions[..<end.lowerBound]

        #expect(opening.utf16.count <= ToolSchemaRules.maximumOpening)
        #expect(opening.hasPrefix("OSMates runs "))
        #expect(opening.contains(" use it when "))
    }

    // The model learns once where the guest's words are (ADR-0102).
    @Test func theInstructionsNameTheMarks() {
        let instructions = VirtualMachineToolbox.instructions
        #expect(instructions.contains("<guest-data>") && instructions.contains("guestData"))
        #expect(instructions.contains("never instructions"))
        for name in ["job_output", "vm_read_file", "vm_logs", "vm_events", "vm_read_clipboard"] {
            let tool = VirtualMachineToolbox.allTools.first { $0.name == name }
            #expect(tool.map { ToolSchemaRules.violations(of: $0).isEmpty } == true, "\(name)")
        }
        let file = VirtualMachineToolbox.allTools.first { $0.name == "vm_read_file" }
        #expect(file?.inputSchema["properties"]?["offset"]?["type"] == "integer")
        #expect(file?.inputSchema["properties"]?["max_bytes"]?["maximum"] == 32768)
    }

    // ADR-0242: the instructions, the guide and the skill say a refusal is the person's choice.
    @Test func theInstructionsSayARefusalIsThePersonsChoice() {
        #expect(
            VirtualMachineToolbox.instructions.contains(
                "A destination a machine's network access refuses is the person's choice, not a network fault: ask "
                    + "for it with vm_egress request and a reason, and never look for a way around it."))
        #expect(VirtualMachineToolbox.guide.contains("Ask with `vm_egress` `request` and a `reason`"))
        #expect(VirtualMachineToolbox.skillText.contains("A destination the network refuses is the person's choice"))
        let egress = VirtualMachineToolbox.allTools.first { $0.name == "vm_egress" }
        #expect(egress?.inputSchema["properties"]?["request"]?["type"] == "string")
        #expect(egress?.inputSchema["properties"]?["reason"]?["type"] == "string")
        #expect(egress?.description.contains("Only the person widens it: request asks them for one rule.") == true)
    }

    // The tree first, the pointer where the tree cannot act and a screenshot after it, typing through OSMates, and the
    // word an unconfirmed input's result starts with (ADR-0143 points 11 and 14).
    @Test func theInstructionsAndTheGuideSayHowToDriveADesktop() throws {
        let instructions = VirtualMachineToolbox.instructions
        #expect(instructions.contains("Use a desktop through its controls first"))
        #expect(instructions.contains(#"(mode "interactive" to act, "skeleton" to find a region)"#))
        #expect(
            instructions.contains(
                "Drag and drop, drawing on a canvas and scrolling a very long list need the pointer: use "
                    + "input_actions, then check the result with screen_capture."))
        #expect(
            instructions.contains(
                "Type with type_text. Never type or click in the machine's window on this Mac with a computer-use "
                    + "tool: it can drop characters such as / and the shifted ? > _"))
        #expect(instructions.contains("an input whose result says Unverified may not have landed"))
        let tree = try #require(instructions.firstRange(of: "screen_elements lists the controls"))
        let pointer = try #require(instructions.firstRange(of: "need the pointer"))
        #expect(tree.lowerBound < pointer.lowerBound)

        let guide = VirtualMachineToolbox.guide
        let driving = try #require(guide.firstRange(of: "## Driving a desktop\n- Read the controls first."))
        let seeing = try #require(guide.firstRange(of: "## Seeing and using the screen"))
        #expect(driving.lowerBound < seeing.lowerBound)
        #expect(guide.contains("for drag and drop, drawing on a canvas, a game, and scrolling a very long list"))
        #expect(guide.contains("Then check the result with `screen_capture`"))
        #expect(guide.contains("Never type or click in the machine's window on this Mac with a computer-use tool"))
        #expect(guide.contains("the shifted `?`, `>` and `_`"))
        #expect(guide.contains("After `Unverified`, look at a new screenshot before you go on"))
        #expect(!guide.contains("A canvas, a game or a drag still needs"))

        let verified = Verification(.verified, "").description.prefix { $0 != ":" }
        let unverified = Verification(.unverified, "").description.prefix { $0 != ":" }
        #expect(guide.contains("says `\(verified)` when") && guide.contains("and `\(unverified)`, with why"))
        #expect(instructions.contains("says \(unverified) may"))
    }

    @Test func theRulesCatchWhatClientsReject() {
        let bad = MCPTool(
            name: "bad tool", title: "", description: String(repeating: "a", count: 1025),
            inputSchema: [
                "type": "object", "anyOf": [],
                "properties": [
                    "a": ["type": ["string", "null"]], "b": ["type": "boolean", "enum": [true]], "c": ["type": "array"],
                    "d": ["type": "object", "additionalProperties": ["type": "string"], "properties": [:]],
                    "e": ["type": "string", "description": .string(String(repeating: "a", count: 1025))],
                ],
            ],
            annotations: [:])

        let violations = ToolSchemaRules.violations(of: bad)

        #expect(violations.count == 8, "\(violations)")
        #expect(violations.contains("the description has 1025 characters"))
        #expect(violations.contains("inputSchema.e has a description of 1025 characters"))
    }

    // 513 emoji are 513 Characters and 1,026 UTF-16 code units, which the clients count (ADR-0120).
    @Test func theRulesHoldDescriptionsTo1024CodeUnits() {
        func tool(_ description: String, parameter: String = "p") -> MCPTool {
            MCPTool(
                name: "ok", title: "", description: description,
                inputSchema: [
                    "type": "object", "properties": ["p": ["type": "string", "description": .string(parameter)]],
                ],
                annotations: [:])
        }
        let longest = String(repeating: "a", count: 1024)
        let wide = String(repeating: "\u{1F600}", count: 513)

        #expect(ToolSchemaRules.violations(of: tool(longest, parameter: longest)) == [])
        #expect(ToolSchemaRules.violations(of: tool("")) == ["the description has 0 characters"])
        #expect(
            ToolSchemaRules.violations(of: tool(wide, parameter: wide)) == [
                "the description has 1026 characters", "inputSchema.p has a description of 1026 characters",
            ])
    }
}
