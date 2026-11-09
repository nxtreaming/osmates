import Foundation
import OSMatesDomain
import OSMatesMCP
import Testing

// The check every tool result in these tests goes through fails what ADR-0130 rules out.
@Suite struct ToolResultCheckTests {
    @Test func anErrorWithoutItsObjectFails() {
        withKnownIssue {
            ToolResultCheck.check(
                MCPToolResult(content: [.text("Wrote 5 bytes.")], structuredContent: ["path": "/x"], isError: true),
                tool: "vm_write_file")
        }
    }

    @Test func aNullFails() {
        withKnownIssue {
            ToolResultCheck.check(
                MCPToolResult(content: [.text("Exited.")], structuredContent: ["signal": .null, "timed_out": false]),
                tool: nil)
        }
    }

    @Test func aFieldTheSchemaLacksFails() {
        withKnownIssue {
            ToolResultCheck.check(
                MCPToolResult(
                    content: [.text("None.")],
                    structuredContent: ["machines": [], "creations": [], "templates": [], "x": 1]),
                tool: "vm_list")
        }
    }

    @Test func aMissingFieldFails() {
        withKnownIssue {
            ToolResultCheck.check(
                MCPToolResult(content: [.text("None.")], structuredContent: ["machines": []]), tool: "vm_list")
        }
    }

    @Test func structuredContentOutsideItsSchemaFails() {
        withKnownIssue {
            ToolResultCheck.check(
                MCPToolResult(content: [.text("Powered dev off.")], structuredContent: ["vm": "dev"]), tool: "vm_stop")
        }
    }

    // The toolbox's value has structured content beside an image too; only the wire leaves it out (ADR-0143).
    @Test func aResultWithoutStructuredContentNeedsAnImageOnTheWire() {
        withKnownIssue {
            ToolResultCheck.check(
                MCPToolResult(content: [.text("Changed."), .image(Data(), mimeType: "image/png")]), tool: "screen_wait")
        }
        withKnownIssue {
            ToolResultCheck.check(
                ["content": [["type": "text", "text": "Changed."]]] as JSONValue, tool: "screen_wait")
        }
        ToolResultCheck.check(
            [
                "content": [
                    ["type": "text", "text": "Changed."], ["type": "image", "data": "", "mimeType": "image/png"],
                ]
            ] as JSONValue, tool: "screen_wait")
    }

    @Test func aFailedChecksFieldsMeetTheToolsSchema() {
        let verification = Verification(.failed, "The guest agent reads back 4 bytes with another SHA-256.")
        let checked = MCPRecovery.checked(
            MCPToolResult(
                content: [.text("Wrote 5 bytes.")],
                structuredContent: [
                    "path": "/x", "bytes": 5,
                    "verification": ["status": "failed", "evidence": .string(verification.evidence)],
                ]),
            verification)
        ToolResultCheck.check(checked, tool: "vm_write_file")
        withKnownIssue {
            var wrong = checked
            if case .object(var fields)? = wrong.structuredContent {
                fields["bytes"] = "five"
                wrong.structuredContent = .object(fields)
            }
            ToolResultCheck.check(wrong, tool: "vm_write_file")
        }
    }

    @Test func aFailureWithItsObjectPasses() {
        ToolResultCheck.check(.failure(Explanation(problem: "No such file.", kind: .wrongInput)), tool: "vm_read_file")
        ToolResultCheck.check(
            MCPToolResult(
                content: [.text("None.")], structuredContent: ["machines": [], "creations": [], "templates": []]),
            tool: "vm_list")
    }
}
