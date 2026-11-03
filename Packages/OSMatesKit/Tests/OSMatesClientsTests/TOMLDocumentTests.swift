import Foundation
import Testing

@testable import OSMatesClients

@Suite struct TOMLDocumentTests {
    let entry = ConfigValue.object([
        ("command", .string(#"/Apps/O "S"\osmates"#)), ("args", .array([.string("mcp"), .string("--profile")])),
    ])
    let path = ["mcp_servers", "osmates"]
    let table = """
        [mcp_servers.osmates]
        command = "/Apps/O \\"S\\"\\\\osmates"
        args = ["mcp", "--profile"]

        """
    let codex = """
        model = "gpt-5"

        [mcp_servers.linear]
        command = "npx"
        env = { LINEAR_TOKEN = "secret" }

        [mcp_servers.osmates]
        command = "/old/osmates"
        args = ["mcp"]

        [mcp_servers.osmates.env]
        TOKEN = "x"

        # Projects
        [projects."/Users/me/code"]
        trust_level = "trusted"

        """

    func edited(_ text: String, _ edit: (inout TOMLDocument) throws -> Void) throws -> String {
        var document = TOMLDocument(text)
        try edit(&document)
        return document.text
    }

    @Test func replacesTheTableAndItsSubtables() throws {
        #expect(
            try edited(codex) { try $0.setEntry(entry, at: path) } == """
                model = "gpt-5"

                [mcp_servers.linear]
                command = "npx"
                env = { LINEAR_TOKEN = "secret" }

                \(table)
                # Projects
                [projects."/Users/me/code"]
                trust_level = "trusted"

                """)
    }

    @Test func removesTheTableAndItsSubtables() throws {
        #expect(
            try edited(codex) { try $0.removeEntry(at: path) } == """
                model = "gpt-5"

                [mcp_servers.linear]
                command = "npx"
                env = { LINEAR_TOKEN = "secret" }

                # Projects
                [projects."/Users/me/code"]
                trust_level = "trusted"

                """)
    }

    @Test func appendsAfterTheLastTable() throws {
        let text = "model = \"gpt-5\" # a comment\n\n[mcp_servers.linear]\ncommand = \"npx\""
        #expect(try edited(text) { try $0.setEntry(entry, at: path) } == text + "\n\n" + table)
        #expect(try edited("") { try $0.setEntry(entry, at: path) } == table)
    }

    @Test func removesTheLastTableWithTheBlankLineBeforeIt() throws {
        let text = "model = \"gpt-5\"\n\n" + table
        #expect(try edited(text) { try $0.removeEntry(at: path) } == "model = \"gpt-5\"\n")
        #expect(try edited(table) { try $0.removeEntry(at: path) } == "")
    }

    @Test func appendingAndRemovingRestoresTheFile() throws {
        let text = "[mcp_servers.linear]\ncommand = \"npx\"\n"
        #expect(
            try edited(text) {
                try $0.setEntry(entry, at: path)
                try $0.removeEntry(at: path)
            } == text)
    }

    @Test func readsTheEntry() throws {
        let document = TOMLDocument(codex)
        #expect(
            try document.entry(at: path)
                == .object([
                    ("command", .string("/old/osmates")), ("args", .array([.string("mcp")])),
                    ("env", .object([("TOKEN", .string("x"))])),
                ]))
        #expect(
            try document.entryText(at: path) == """
                [mcp_servers.osmates]
                command = "/old/osmates"
                args = ["mcp"]
                [mcp_servers.osmates.env]
                TOKEN = "x"

                """)
        #expect(try TOMLDocument(table).entry(at: path) == entry)
        #expect(try document.entry(at: ["mcp_servers", "github"]) == nil)
    }

    @Test func ignoresBracketsInArraysAndStrings() throws {
        let text = """
            [mcp_servers.osmates]
            command = 'C:\\raw [path]'
            args = [
              "mcp", # the subcommand
            [ "nested" ],
            ]
            note = "[not.a.table] # nor a comment"
            text = \"\"\"
            [still.a.string]
            \"\"\"

            [mcp_servers.linear]
            command = "npx"

            """
        let document = TOMLDocument(text)
        #expect(
            try document.entry(at: path)
                == .object([
                    ("command", .string(#"C:\raw [path]"#)),
                    ("args", .array([.string("mcp"), .array([.string("nested")])])),
                    ("note", .string("[not.a.table] # nor a comment")),
                    ("text", .string("[still.a.string]\n")),
                ]))
        let removed = try edited(text) { try $0.removeEntry(at: path) }
        #expect(removed == "[mcp_servers.linear]\ncommand = \"npx\"\n")
    }

    @Test func readsAnEscapeOnlyFromHexDigits() throws {
        let text = "[mcp_servers.osmates]\n" + #"command = "\u0041\u+041\u-000\U0001F600\U+001F600""# + "\n"
        #expect(try TOMLDocument(text).entry(at: path) == .object([("command", .string("A\u{1F600}"))]))
    }

    @Test func matchesQuotedHeaderKeys() throws {
        let text = "[ mcp_servers . \"osmates\" ]\ncommand = \"x\"\n"
        #expect(try TOMLDocument(text).entry(at: path) == .object([("command", .string("x"))]))
    }

    @Test func rejectsWhatItCannotRead() {
        #expect(throws: SyntaxError.self) { try TOMLDocument("a = \"open\n[mcp_servers.osmates]\n").entry(at: path) }
        #expect(throws: SyntaxError.self) { try TOMLDocument("[mcp_servers.osmates\n").entry(at: path) }
        #expect(throws: SyntaxError.self) { try TOMLDocument("[mcp_servers.osmates]\nargs = [1, }\n").entry(at: path) }
        #expect(throws: SyntaxError.self) { try TOMLDocument("[mcp_servers.osmates]\ncommand\n").entry(at: path) }
    }
}
