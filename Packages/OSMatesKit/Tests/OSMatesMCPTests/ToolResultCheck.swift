import Foundation
import OSMatesAPI
import OSMatesMCP
import OSMatesTesting
import Testing

// Every tool result the tests read, strictly against its tool's output schema and mcp/error.json (ADR-0130).
enum ToolResultCheck {
    static let outputs = Locked<[String: ToolOutputs.Output]>([:])

    static func output(of tool: String) throws -> ToolOutputs.Output {
        if let known = outputs.value[tool] {
            return known
        }
        let output = try ToolOutputs.output(of: tool)
        outputs.withLock { $0[tool] = output }
        return output
    }

    static func check(_ result: MCPToolResult, tool: String?, sourceLocation: SourceLocation = #_sourceLocation) {
        let hasImage = result.content.contains { if case .image = $0 { true } else { false } }
        check(
            structured: result.structuredContent, isError: result.isError, hasImage: hasImage, tool: tool,
            sourceLocation: sourceLocation)
    }

    // A tools/call result as the server answers it.
    static func check(_ result: JSONValue, tool: String?, sourceLocation: SourceLocation = #_sourceLocation) {
        let hasImage = result["content"]?.arrayValue?.contains { $0["type"] == "image" } ?? false
        check(
            structured: result["structuredContent"], isError: result["isError"] == true, hasImage: hasImage, tool: tool,
            sourceLocation: sourceLocation)
    }

    static func check(
        structured: JSONValue?, isError: Bool, hasImage: Bool, tool: String?, sourceLocation: SourceLocation
    ) {
        for path in structured.map({ nulls(in: $0, at: "structuredContent") }) ?? [] {
            Issue.record("null at \(path)", sourceLocation: sourceLocation)
        }
        let schema: JSONSchema?
        do {
            switch try tool.map(output(of:)) {
            case .schema(let output)?:
                schema = output
            case ToolOutputs.Output.none?:
                if !isError, structured != nil {
                    Issue.record("\(tool ?? "") declares no structured content", sourceLocation: sourceLocation)
                }
                schema = nil
            case nil:
                schema = nil
            }
        } catch {
            Issue.record("\(error)", sourceLocation: sourceLocation)
            return
        }
        guard isError else {
            guard let schema else { return }
            guard let structured else {
                if !hasImage {
                    Issue.record("\(tool ?? "") answered without structured content", sourceLocation: sourceLocation)
                }
                return
            }
            validate(structured, against: schema, sourceLocation: sourceLocation)
            return
        }
        guard case .object(var fields)? = structured, case .object? = fields["error"] else {
            Issue.record("an isError result without structuredContent.error", sourceLocation: sourceLocation)
            return
        }
        var failure: [String: JSONValue] = ["error": fields.removeValue(forKey: "error") ?? [:]]
        if Set(fields.keys).isSubset(of: ["job", "state"]) {
            failure.merge(fields) { $1 }
            fields = [:]
        }
        do {
            validate(.object(failure), against: try ToolOutputs.errorSchema(), sourceLocation: sourceLocation)
        } catch {
            Issue.record("\(error)", sourceLocation: sourceLocation)
        }
        if !fields.isEmpty, let schema {
            validate(.object(fields), against: schema, sourceLocation: sourceLocation)
        }
    }

    static func validate(_ value: JSONValue, against schema: JSONSchema, sourceLocation: SourceLocation) {
        do {
            let violations = try SchemaValidator(schema).violations(of: JSONEncoder().encode(value), mode: .strict)
            for violation in violations {
                Issue.record("structuredContent \(violation)", sourceLocation: sourceLocation)
            }
        } catch {
            Issue.record("\(error)", sourceLocation: sourceLocation)
        }
    }

    static func nulls(in value: JSONValue, at path: String) -> [String] {
        switch value {
        case .null: [path]
        case .object(let members): members.flatMap { nulls(in: $0.value, at: "\(path).\($0.key)") }
        case .array(let items): items.enumerated().flatMap { nulls(in: $0.element, at: "\(path)[\($0.offset)]") }
        default: []
        }
    }
}
