import Foundation
import OSMatesMCP
import Testing

// Every tool result the tests produce (ADR-0130).
enum ToolResultCheck {
    static let kinds: Set<String> = ["failed", "temporary", "wrongInput"]

    static func check(_ result: MCPToolResult, sourceLocation: SourceLocation = #_sourceLocation) {
        check(structured: result.structuredContent, isError: result.isError, sourceLocation: sourceLocation)
    }

    // A tools/call result as the server answers it.
    static func check(_ result: JSONValue, sourceLocation: SourceLocation = #_sourceLocation) {
        check(
            structured: result["structuredContent"], isError: result["isError"] == true, sourceLocation: sourceLocation)
    }

    static func check(structured: JSONValue?, isError: Bool, sourceLocation: SourceLocation) {
        for path in structured.map({ nulls(in: $0, at: "structuredContent") }) ?? [] {
            Issue.record("null at \(path)", sourceLocation: sourceLocation)
        }
        guard isError else { return }
        guard case .object(let error)? = structured?["error"] else {
            Issue.record("an isError result without structuredContent.error", sourceLocation: sourceLocation)
            return
        }
        #expect(error["message"]?.stringValue != nil, sourceLocation: sourceLocation)
        #expect(kinds.contains(error["kind"]?.stringValue ?? ""), sourceLocation: sourceLocation)
        #expect(error["actions"]?.arrayValue != nil, sourceLocation: sourceLocation)
        if let code = error["code"] {
            #expect(code.stringValue != nil, sourceLocation: sourceLocation)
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
