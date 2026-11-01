import OSMatesDomain
import OSMatesMCP
import Testing

// The check every tool result in these tests goes through fails what ADR-0130 rules out.
@Suite struct ToolResultCheckTests {
    @Test func anErrorWithoutItsObjectFails() {
        withKnownIssue {
            ToolResultCheck.check(
                MCPToolResult(content: [.text("Wrote 5 bytes.")], structuredContent: ["path": "/x"], isError: true))
        }
    }

    @Test func aNullFails() {
        withKnownIssue {
            ToolResultCheck.check(
                MCPToolResult(content: [.text("Exited.")], structuredContent: ["signal": .null, "timed_out": false]))
        }
    }

    @Test func aFailureWithItsObjectPasses() {
        ToolResultCheck.check(.failure(Explanation(problem: "No such file.", kind: .wrongInput)))
        ToolResultCheck.check(MCPToolResult(content: [.text("None.")], structuredContent: ["machines": []]))
    }
}
