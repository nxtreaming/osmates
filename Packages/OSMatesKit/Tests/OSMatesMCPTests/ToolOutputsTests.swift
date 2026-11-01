import Foundation
import OSMatesAPI
import OSMatesDomain
import OSMatesMCP
import OSMatesTesting
import Testing

// Every tool's output schema builds from its types; MCP's tests validate each result against it (ADR-0130 point 7).
@Suite struct ToolOutputsTests {
    // What a published schema keeps to: an object at the root, every $ref one of its own $defs, no null.
    static func problems(of schema: JSONSchema) -> [String] {
        var found: [String] = []
        if schema.type != .object {
            found.append("the root is no object")
        }
        let definitions = schema.definitions ?? [:]
        _ = schema.rewritten { node in
            if let name = node.referencedName, definitions[name] == nil {
                found.append("$ref \(name) names no definition")
            }
            if node.values?.isEmpty == true {
                found.append("an empty enum")
            }
            return node
        }
        return found
    }

    @Test(arguments: VirtualMachineToolbox.allTools.map(\.name))
    func everyToolHasAnOutput(_ tool: String) throws {
        guard case .schema(let schema) = try ToolOutputs.output(of: tool) else { return }
        #expect(Self.problems(of: schema).isEmpty, "\(tool): \(Self.problems(of: schema))")
        let text = String(decoding: try JSONEncoder().encode(schema), as: UTF8.self)
        #expect(!text.contains(#""null""#), "\(tool)")
    }

    @Test func jsonValuesMeetTheirSchema() throws {
        let placeholder = JSONValue.schemaPlaceholder
        #expect(try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(placeholder)) == placeholder)
        let samples: [JSONValue] = [
            placeholder, .bool(true), .number(2.5), .array([.string("a"), .number(1)]),
            .object(["n": .object(["list": .array([.bool(false)])])]),
        ]
        for context in [SchemaContext.commandLine, .agents] {
            let validator = try SchemaValidator(try TypeSchema.document(for: JSONValue.self, context: context))
            for sample in samples {
                let violations = try validator.violations(of: JSONEncoder().encode(sample), mode: .strict)
                #expect(violations.isEmpty, "\(sample) in \(context): \(violations)")
            }
        }
    }

    @Test func toolsWithoutStructuredContentAreTheOnesWithImagesOrTextOnly() throws {
        let none = try VirtualMachineToolbox.allTools.map(\.name).filter { try ToolOutputs.output(of: $0) == .none }
        #expect(Set(none) == ["vm_stop", "screen_capture", "input_actions", "control_release"])
    }

    @Test func anUnknownToolHasNoEntry() {
        #expect(throws: ToolOutputs.Failure.unknownTool("vm_nothing")) { try ToolOutputs.output(of: "vm_nothing") }
    }

    @Test func aJobToolIsItsHandleOrItsResult() throws {
        guard case .schema(let schema) = try ToolOutputs.output(of: "vm_suspend") else {
            Issue.record("vm_suspend has no schema")
            return
        }
        let branches = try #require(schema.anyOf)
        #expect(branches.count == 2)
        #expect(branches[0].properties?["state"] == .enumeration(["running"]))
        #expect(branches[1].required?.contains("job") == true)
    }

    @Test func theErrorAndTheResourcesBuild() throws {
        let error = try ToolOutputs.errorSchema()
        #expect(Self.problems(of: error).isEmpty)
        #expect(error.required == ["error"])
        let resources = try ToolOutputs.resources()
        #expect(resources.map(\.uriTemplate) == ["osmates://{vm}/info", "osmates://{vm}/events"])
        #expect(resources[0].schema.properties?["failure"] == nil)
        #expect(resources[1].schema.type == .array)
        let reference = try ToolOutputs.reference()
        #expect(reference.tools.count == VirtualMachineToolbox.allTools.count)
    }
}
