import Foundation
import Testing

@testable import OSMatesClients

@Suite struct JSONCDocumentTests {
    let entry = ConfigValue.object([("command", .string("/bin/osmates")), ("args", .array([.string("mcp")]))])
    let path = ["mcpServers", "osmates"]

    func edited(_ text: String, _ edit: (inout JSONCDocument) throws -> Void) throws -> String {
        var document = JSONCDocument(text)
        try edit(&document)
        return document.text
    }

    @Test func insertsAfterTrailingCommasAndKeepsComments() throws {
        let text = """
            {
              // Servers osmates leaves alone.
              "mcpServers": {
                "linear": { "command": "npx", "args": ["linear"] }, // a note
              },
              /* block */ "theme": "dark",
            }

            """
        #expect(
            try edited(text) { try $0.setEntry(entry, at: path) } == """
                {
                  // Servers osmates leaves alone.
                  "mcpServers": {
                    "linear": { "command": "npx", "args": ["linear"] }, // a note
                    "osmates": {
                      "command": "/bin/osmates",
                      "args": ["mcp"]
                    }
                  },
                  /* block */ "theme": "dark",
                }

                """)
    }

    @Test func insertsWithoutATrailingComma() throws {
        let text = """
            {
                "mcpServers": {
                    "linear": {"command": "npx"} // a note
                }
            }
            """
        let result = try edited(text) { try $0.setEntry(entry, at: path) }
        #expect(
            result == """
                {
                    "mcpServers": {
                        "linear": {"command": "npx"}, // a note
                        "osmates": {
                            "command": "/bin/osmates",
                            "args": ["mcp"]
                        }
                    }
                }
                """)
    }

    @Test func insertsWithTheFilesTabs() throws {
        let text = "{\n\t\"servers\": {},\n\t\"inputs\": []\n}\n"
        let result = try edited(text) { try $0.setEntry(entry, at: ["servers", "osmates"]) }
        #expect(
            result
                == "{\n\t\"servers\": {\n\t\t\"osmates\": {\n\t\t\t\"command\": \"/bin/osmates\",\n\t\t\t\"args\": [\"mcp\"]\n"
                + "\t\t}\n\t},\n\t\"inputs\": []\n}\n")
        #expect(try strictJSON(result) != nil)
    }

    @Test func createsMissingParents() throws {
        let text = "{\n  \"theme\": \"dark\"\n}\n"
        let result = try edited(text) { try $0.setEntry(entry, at: ["mcp", "servers", "osmates"]) }
        #expect(
            result == """
                {
                  "theme": "dark",
                  "mcp": {
                    "servers": {
                      "osmates": {
                        "command": "/bin/osmates",
                        "args": ["mcp"]
                      }
                    }
                  }
                }

                """)
    }

    @Test(arguments: ["", "  \n", "{}", "{ }\n"])
    func fillsEmptyDocuments(_ text: String) throws {
        let result = try edited(text) { try $0.setEntry(entry, at: path) }
        #expect(result.hasPrefix("{\n  \"mcpServers\": {\n    \"osmates\": {\n      \"command\": \"/bin/osmates\""))
        #expect(try strictJSON(result) != nil)
    }

    @Test func replacesTheValueInPlace() throws {
        let text = """
            {
              "mcpServers": {
                "osmates": {"command": "/old/osmates", "args": ["mcp", "--profile", "full"],},
                "github": {"command": "gh"}
              }
            }
            """
        let result = try edited(text) { try $0.setEntry(entry, at: path) }
        #expect(
            result == """
                {
                  "mcpServers": {
                    "osmates": {
                      "command": "/bin/osmates",
                      "args": ["mcp"]
                    },
                    "github": {"command": "gh"}
                  }
                }
                """)
    }

    @Test func readsAnEntryWithCommentsAndTrailingCommas() throws {
        let text = #"{"mcpServers": {"osmates": {"command": "/bin/osmates", /* x */ "args": ["mcp",],}}}"#
        let document = JSONCDocument(text)
        #expect(try document.entry(at: path) == entry)
        #expect(
            try document.entryText(at: path) == #""osmates": {"command": "/bin/osmates", /* x */ "args": ["mcp",],}"#)
        #expect(try document.entry(at: ["mcpServers", "linear"]) == nil)
    }

    @Test func skipsBracesAndEscapesInStrings() throws {
        let text = #"{"note": "a } \" { // not a comment \\", "mcpServers": {"x": "]["}}"#
        let result = try edited(text) { try $0.setEntry(entry, at: path) }
        #expect(result.hasPrefix(#"{"note": "a } \" { // not a comment \\", "mcpServers": {"x": "][","#))
        let object = try #require(try strictJSON(result) as? [String: Any])
        #expect(object["note"] as? String == #"a } " { // not a comment \"#)
    }

    @Test func removesAMiddleMemberWithItsLine() throws {
        let text = """
            {
              "mcpServers": {
                "linear": {"command": "npx"},
                "osmates": {
                  "command": "/bin/osmates"
                }, // added by osmates
                "github": {"command": "gh"}
              }
            }
            """
        #expect(
            try edited(text) { try $0.removeEntry(at: path) } == """
                {
                  "mcpServers": {
                    "linear": {"command": "npx"},
                    "github": {"command": "gh"}
                  }
                }
                """)
    }

    @Test func removesTheLastMemberWithTheCommaBeforeIt() throws {
        let text = "{\n  \"mcpServers\": {\n    \"linear\": {},\n    \"osmates\": {}\n  }\n}\n"
        let result = try edited(text) { try $0.removeEntry(at: path) }
        #expect(result == "{\n  \"mcpServers\": {\n    \"linear\": {}\n  }\n}\n")
        #expect(try strictJSON(result) != nil)
    }

    @Test func removesFromOneLine() throws {
        #expect(
            try edited(#"{"mcpServers": {"a": 1, "osmates": 2, "b": 3}}"#) { try $0.removeEntry(at: path) }
                == #"{"mcpServers": {"a": 1, "b": 3}}"#)
        #expect(
            try edited(#"{"mcpServers": {"a": 1, "osmates": 2}}"#) { try $0.removeEntry(at: path) }
                == #"{"mcpServers": {"a": 1}}"#)
        #expect(
            try edited(#"{"mcpServers": {"osmates": 2}}"#) { try $0.removeEntry(at: path) } == #"{"mcpServers": {}}"#)
    }

    @Test func keepsATrailingCommaStyleWhenRemoving() throws {
        let text = "{\n  \"mcpServers\": {\n    \"linear\": {},\n    \"osmates\": {},\n  },\n}\n"
        #expect(
            try edited(text) { try $0.removeEntry(at: path) }
                == "{\n  \"mcpServers\": {\n    \"linear\": {},\n  },\n}\n")
    }

    @Test func insertingAndRemovingRestoresTheFile() throws {
        let text = """
            {
              "mcpServers": {
                "github": {"command": "gh", "env": {"GITHUB_TOKEN": "secret"}}
              },
              "globalShortcut": ""
            }

            """
        let result = try edited(text) {
            try $0.setEntry(entry, at: path)
            try $0.removeEntry(at: path)
        }
        #expect(result == text)
    }

    @Test func leavesAMissingEntryAlone() throws {
        let text = "{\n  // nothing here\n}\n"
        #expect(try edited(text) { try $0.removeEntry(at: path) } == text)
        #expect(try edited("") { try $0.removeEntry(at: path) } == "")
    }

    @Test func rejectsWhatItCannotEdit() {
        #expect(throws: SyntaxError.self) { try JSONCDocument("[1, 2]").entry(at: path) }
        #expect(throws: SyntaxError.self) { try JSONCDocument(#"{"mcpServers": [] }"#).entry(at: path) }
        #expect(throws: SyntaxError.self) { try JSONCDocument("{\n\"a\": 1\n\"b\": 2}").entry(at: path) }
        #expect(throws: SyntaxError.self) { try JSONCDocument(#"{"a": "open}"#).entry(at: path) }
        #expect(throws: SyntaxError.self) { try JSONCDocument("{ /* open").entry(at: path) }
    }

    private func strictJSON(_ text: String) throws -> Any? {
        try JSONSerialization.jsonObject(with: Data(text.utf8))
    }
}
