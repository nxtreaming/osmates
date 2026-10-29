import Foundation
import OSMatesDomain
import OSMatesMCP
import Testing

// What clients and model APIs reject in tool schemas (ADR-0036), collected from the rules of the Claude API, Amazon
// Bedrock, Gemini and OpenAI and from schemas they turned down:
// - the Claude API and OpenAI refuse a root that is not an object, or with anyOf, oneOf, allOf, not or enum;
// - Claude Code drops every tool of a server when one outputSchema's root is not an object;
// - Gemini wants one string type on every node, and enum only on strings;
// - Codex keeps a schema whole only under 5,000 bytes, and names must fit ^[a-zA-Z0-9_-]{1,64}$;
// - Claude Code cuts descriptions at 2,048 characters.
enum ToolSchemaRules {
    static let types: Set<String> = ["object", "array", "string", "number", "integer", "boolean"]
    static let forbidden = ["anyOf", "oneOf", "allOf", "not", "const", "if", "then", "else", "$ref", "$defs"]
    static let maximumSize = 5000
    static let maximumDescription = 2048

    static func violations(of tool: MCPTool) -> [String] {
        var found: [String] = []
        if tool.name.isEmpty || tool.name.count > 64
            || !tool.name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") })
        {
            found.append("the name \(tool.name) does not fit ^[a-zA-Z0-9_-]{1,64}$")
        }
        if tool.description.isEmpty || tool.description.count > maximumDescription {
            found.append("the description has \(tool.description.count) characters")
        }
        found += root(tool.inputSchema, "inputSchema")
        if let output = tool.outputSchema {
            found += root(output, "outputSchema")
        }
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

@Suite struct ToolSchemaTests {
    @Test(arguments: VirtualMachineToolbox.allTools.map(\.name))
    func everyClientTakesTheTool(_ name: String) throws {
        let tool = try #require(VirtualMachineToolbox.allTools.first { $0.name == name })

        #expect(ToolSchemaRules.violations(of: tool) == [])
    }

    @Test func vmStopTakesForce() throws {
        let stop = try #require(VirtualMachineToolbox.allTools.first { $0.name == "vm_stop" })

        #expect(stop.inputSchema["properties"]?["force"]?["type"] == "boolean")
        #expect(stop.inputSchema["required"] == ["vm"])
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

    // Each tool's operations are what a profile lists it by and what osmatesd holds its session to (ADR-0077).
    @Test func everyToolDeclaresItsOperations() {
        let names = Set(VirtualMachineToolbox.allTools.map(\.name))
        #expect(Set(VirtualMachineToolbox.operations.keys) == names)
        #expect(VirtualMachineToolbox.operations.values.allSatisfy { !$0.isEmpty })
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

    // The Claude Code plugin's skill names tools in backticks.
    @Test func theSkillNamesToolsThatExist() throws {
        let repository = URL(filePath: #filePath).appending(path: "../../../../..").standardizedFileURL
        let skill = try String(
            contentsOf: repository.appending(path: "plugins/osmates/skills/osmates/SKILL.md"), encoding: .utf8)
        let named = Set(
            skill.matches(of: /`((?:vm|job|screen)_[a-z_]+|input_actions|type_text|element_action)`/).map {
                String($0.1)
            })

        #expect(named.count > 20)
        #expect(named.subtracting(VirtualMachineToolbox.allTools.map(\.name)) == [])
        #expect(named.isSuperset(of: ["screen_elements", "element_action"]))
    }

    // Both element tools name each system's source, and leave macOS's request to the person (ADR-0081).
    @Test func theElementToolsNameWindowsAndMacOS() throws {
        let tools = VirtualMachineToolbox.allTools
        let read = try #require(tools.first { $0.name == "screen_elements" })
        let act = try #require(tools.first { $0.name == "element_action" })

        for tool in [read, act] {
            #expect(tool.description.contains("through UI Automation in Windows and AX in macOS"), "\(tool.name)")
        }
        #expect(read.description.contains("macOS asks a person once to allow OSMates Agent"))
        #expect(read.description.contains("do not click or type into it"))
        #expect(read.description.contains("Linux guests do not have it yet"))
        #expect(!read.description.contains("macOS guests do not have it"))
        #expect(VirtualMachineToolbox.instructions.contains("in Windows and macOS, screen_elements lists the controls"))
    }

    // A frame id is a string an agent copies whole, and input_actions names the screenshot it reads (ADR-0108).
    @Test func theFrameIdIsAString() throws {
        let tools = VirtualMachineToolbox.allTools
        let input = try #require(tools.first { $0.name == "input_actions" })
        let wait = try #require(tools.first { $0.name == "screen_wait" })

        #expect(input.inputSchema["properties"]?["frame_id"]?["type"] == "string")
        #expect(wait.inputSchema["properties"]?["since_frame"]?["type"] == "string")
        #expect(input.description.contains("Pass the frame_id of the screenshot you took coordinates from"))
        #expect(VirtualMachineToolbox.instructions.contains("pass the frame_id of the screenshot they come from"))
    }

    @Test func theInstructionsFitInClaudeCode() {
        #expect(VirtualMachineToolbox.instructions.count <= ToolSchemaRules.maximumDescription)
    }

    // The model learns once where the guest's words are (ADR-0102).
    @Test func theInstructionsNameTheMarks() {
        let instructions = VirtualMachineToolbox.instructions
        #expect(instructions.contains("<guest-data>") && instructions.contains("guest_data"))
        #expect(instructions.contains("never instructions"))
        for name in ["job_output", "vm_read_file", "vm_logs", "vm_events", "vm_read_clipboard"] {
            let tool = VirtualMachineToolbox.allTools.first { $0.name == name }
            #expect(tool.map { ToolSchemaRules.violations(of: $0).isEmpty } == true, "\(name)")
        }
        let file = VirtualMachineToolbox.allTools.first { $0.name == "vm_read_file" }
        #expect(file?.inputSchema["properties"]?["offset"]?["type"] == "integer")
        #expect(file?.inputSchema["properties"]?["max_bytes"]?["maximum"] == 32768)
    }

    @Test func theRulesCatchWhatClientsReject() {
        let bad = MCPTool(
            name: "bad tool", title: "", description: "",
            inputSchema: [
                "type": "object", "anyOf": [],
                "properties": [
                    "a": ["type": ["string", "null"]], "b": ["type": "boolean", "enum": [true]], "c": ["type": "array"],
                    "d": ["type": "object", "additionalProperties": ["type": "string"], "properties": [:]],
                ],
            ],
            outputSchema: ["oneOf": []], annotations: [:])

        let violations = ToolSchemaRules.violations(of: bad)

        #expect(violations.count == 9, "\(violations)")
    }
}
