import Foundation
import OSMatesAPI
import OSMatesMCP
import OSMatesTesting
import Testing

// Every tool result the tests read, strictly against its tool's output schema and mcp/error.json (ADR-0130).
enum ToolResultCheck {
    static let outputs = Locked<[String: JSONSchema]>([:])

    static func output(of tool: String) throws -> JSONSchema {
        if let known = outputs.value[tool] {
            return known
        }
        let output = try ToolOutputs.output(of: tool)
        outputs.withLock { $0[tool] = output }
        return output
    }

    // The toolbox's value, which has structured content beside an image too (ADR-0143).
    static func check(_ result: MCPToolResult, tool: String?, sourceLocation: SourceLocation = #_sourceLocation) {
        check(
            structured: result.structuredContent, isError: result.isError, hasImage: false, tool: tool,
            sourceLocation: sourceLocation)
    }

    // A tools/call result as the server answers it, which leaves structured content out beside an image.
    static func check(_ result: JSONValue, tool: String?, sourceLocation: SourceLocation = #_sourceLocation) {
        let hasImage = result["content"]?.arrayValue?.contains { $0["type"] == "image" } ?? false
        check(
            structured: result["structuredContent"], isError: result["isError"] == true, hasImage: hasImage, tool: tool,
            sourceLocation: sourceLocation)
    }

    static func check(
        structured: JSONValue?, isError: Bool, hasImage: Bool, tool: String?, sourceLocation: SourceLocation
    ) {
        for problem in problems(structured: structured, isError: isError, hasImage: hasImage, tool: tool) {
            Issue.record(Comment(rawValue: problem), sourceLocation: sourceLocation)
        }
    }

    // What `check` records, for a caller outside a test, such as the mcp-messages fuzz target.
    static func problems(structured: JSONValue?, isError: Bool, hasImage: Bool, tool: String?) -> [String] {
        var problems = structured.map { nulls(in: $0, at: "structuredContent").map { "null at \($0)" } } ?? []
        let schema: JSONSchema?
        do {
            schema = try tool.map(output(of:))
        } catch {
            return problems + ["\(error)"]
        }
        guard isError else {
            guard let schema else { return problems }
            guard let structured else {
                return problems + (hasImage ? [] : ["\(tool ?? "") answered without structured content"])
            }
            return problems + violations(of: structured, against: schema)
        }
        guard case .object(var fields)? = structured, case .object? = fields["error"] else {
            return problems + ["an isError result without structuredContent.error"]
        }
        var failure: [String: JSONValue] = ["error": fields.removeValue(forKey: "error") ?? [:]]
        if Set(fields.keys).isSubset(of: ["job", "state"]) {
            failure.merge(fields) { $1 }
            fields = [:]
        }
        do {
            problems += violations(of: .object(failure), against: try ToolOutputs.errorSchema())
        } catch {
            problems.append("\(error)")
        }
        if !fields.isEmpty, let schema {
            problems += violations(of: .object(fields), against: schema)
        }
        return problems
    }

    static func violations(of value: JSONValue, against schema: JSONSchema) -> [String] {
        do {
            return try SchemaValidator(schema).violations(of: JSONEncoder().encode(value), mode: .strict).map {
                "structuredContent \($0)"
            }
        } catch {
            return ["\(error)"]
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
