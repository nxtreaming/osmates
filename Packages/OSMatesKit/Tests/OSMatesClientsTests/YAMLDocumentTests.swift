import Foundation
import Testing

@testable import OSMatesClients

@Suite struct YAMLDocumentTests {
    let entry = ConfigValue.object([
        ("command", .string("/Apps/osmates")), ("args", .array([.string("mcp"), .string("--profile")])),
        ("enabled", .bool(true)), ("elicitation", .object([("enabled", .bool(false))])),
    ])
    let path = ["mcp_servers", "osmates"]
    // `entry` at the servers' indentation of 2.
    let rendered = """
          osmates:
            command: "/Apps/osmates"
            args: ["mcp", "--profile"]
            enabled: true
            elicitation:
              enabled: false

        """
    static let hermes = """
        _config_version: 52
        model:
          default: anthropic/claude-sonnet-4.5
          provider: openrouter
        toolsets:
        - hermes-cli
        - web
        system_prompt: |
          You are Hermes.
          \tTabs stay in a block scalar.
        mcp_servers:
          github:
            command: npx
            args:
              - -y
              - '@modelcontextprotocol/server-github'
            env:
              GITHUB_PERSONAL_ACCESS_TOKEN: ${GITHUB_TOKEN}
          # OSMates
          osmates:
            command: /old/osmates
            args: [mcp]
        # Terminal backend
        terminal:
          backend: local

        """
    static let oldEntry = "  osmates:\n    command: /old/osmates\n    args: [mcp]\n"

    func edited(_ text: String, _ edit: (inout YAMLDocument) throws -> Void) throws -> String {
        var document = YAMLDocument(text)
        try edit(&document)
        return document.text
    }

    @Test func replacesTheEntryAndKeepsEveryOtherByte() throws {
        let result = try edited(Self.hermes) { try $0.setEntry(entry, at: path) }

        #expect(result == Self.hermes.replacing(Self.oldEntry, with: rendered))
    }

    @Test func setsOneMemberAndKeepsTheOthers() throws {
        let text = """
            mcp_servers:
              osmates:
                command: /Apps/osmates
                args:
                  - mcp
                tools:
                  include:
                    - screen_capture
                # mine
                timeout: 120
            terminal: {}

            """
        let arguments = try edited(text) {
            try $0.setEntry(.array([.string("mcp"), .string("--profile")]), at: path + ["args"])
        }
        #expect(arguments == text.replacing("    args:\n      - mcp\n", with: "    args: [\"mcp\", \"--profile\"]\n"))
        let elicitation = try edited(text) { try $0.setEntry(.bool(false), at: path + ["elicitation", "enabled"]) }
        #expect(
            elicitation
                == text.replacing(
                    "    timeout: 120\n", with: "    timeout: 120\n    elicitation:\n      enabled: false\n"))
        #expect(try YAMLDocument(elicitation).entry(at: path + ["elicitation", "enabled"]) == .bool(false))
    }

    @Test(arguments: [2, 4])
    func addsAfterTheLastServer(_ width: Int) throws {
        let unit = String(repeating: " ", count: width)
        let text =
            "mcp_servers:\n\(unit)github:\n\(unit + unit)command: npx\n\n# Terminal\nterminal:\n\(unit)backend: local\n"
        let added = ConfigValue.object([("command", .string("/Apps/osmates")), ("args", .array([.string("mcp")]))])

        let result = try edited(text) { try $0.setEntry(added, at: path) }

        let osmates = "\(unit)osmates:\n\(unit + unit)command: \"/Apps/osmates\"\n\(unit + unit)args: [\"mcp\"]\n"
        #expect(result == text.replacing("command: npx\n", with: "command: npx\n" + osmates))
    }

    // Lines of the last server's text that read as comments, and under `+` its blank lines at the end, stay its own.
    @Test(arguments: [
        "    args:\n      - -c\n      - |\n        run-it\n        # keep\n",
        "    description: 'first\n      # second'\n",
        "    description: |+\n      text\n\n\n",
        "    description: >2+\n      text\n      # more\n\n",
        "    env:\n      A: b\n      # mine\n",
    ])
    func addsAfterTheTextOfTheLastServer(_ server: String) throws {
        let servers = "mcp_servers:\n  tool:\n    command: bash\n" + server
        let added = ConfigValue.object([("command", .string("/Apps/osmates"))])

        let result = try edited(servers + "terminal: y\n") { try $0.setEntry(added, at: path) }

        #expect(result == servers + "  osmates:\n    command: \"/Apps/osmates\"\n" + "terminal: y\n")
    }

    @Test func appendsTheParentsAtTheEnd() throws {
        let nested = "mcp_servers:\n" + rendered
        #expect(try edited("model: x\n") { try $0.setEntry(entry, at: path) } == "model: x\n" + nested)
        #expect(try edited("model: x") { try $0.setEntry(entry, at: path) } == "model: x\n" + nested)
        #expect(try edited("") { try $0.setEntry(entry, at: path) } == nested)
        #expect(try edited(" \n\n") { try $0.setEntry(entry, at: path) } == nested)
        #expect(try edited("# mine\n") { try $0.setEntry(entry, at: path) } == "# mine\n" + nested)
    }

    @Test(arguments: [
        ("mcp_servers:\n", "mcp_servers:\n"), ("mcp_servers: {}\n", "mcp_servers:\n"),
        ("mcp_servers: ~\n", "mcp_servers:\n"), ("mcp_servers: null # none\n", "mcp_servers: # none\n"),
    ])
    func fillsAnEmptyParent(_ text: String, _ parent: String) throws {
        let result = try edited("model: x\n" + text + "terminal: y\n") { try $0.setEntry(entry, at: path) }

        #expect(result == "model: x\n" + parent + rendered + "terminal: y\n")
    }

    @Test(arguments: [
        "", "model: x\n", "model: x\nmcp_servers:\n  github:\n    command: npx\nterminal: y\n",
        hermes.replacing(oldEntry, with: ""), "%YAML 1.1\n---\nmodel: x\n",
        "--- # doc\nmcp_servers:\n  github:\n    command: npx\n",
    ])
    func removesTheEntryAndItsEmptyParents(_ original: String) throws {
        #expect(
            try edited(original) {
                try $0.setEntry(entry, at: path)
                try $0.removeEntry(at: path)
            } == original)
        #expect(
            try edited(Self.hermes) { try $0.removeEntry(at: path) } == Self.hermes.replacing(Self.oldEntry, with: ""))
    }

    @Test func keepsAParentWithComments() throws {
        let text = "mcp_servers:\n  # none yet\nterminal: y\n"
        let installed = try edited(text) { try $0.setEntry(entry, at: path) }
        #expect(installed == "mcp_servers:\n" + rendered + "  # none yet\nterminal: y\n")
        #expect(try edited(installed) { try $0.removeEntry(at: path) } == text)
        let commented = "mcp_servers: # mine\n" + rendered
        #expect(try edited(commented) { try $0.removeEntry(at: path) } == "mcp_servers: # mine\n")
    }

    @Test func readsTheEntryAsHermesWritesIt() throws {
        let text = """
            mcp_servers:
              "osmates":
                command: "/Apps/O \\"S\\" \\\\ \\u00e9 \\U0001F600" # the app's helper
                args: ['mcp', 'it''s', plain, "--profile"]
                list:
                - a
                - 'b'
                offset:
                  - 1
                  - 2.5
                enabled: yes
                retry: off
                timeout: 300
                  # seconds
                flow: {a: 1, "b": [x, "y"]}
              other:
                command: x

            """
        let document = YAMLDocument(text)

        #expect(
            try document.entry(at: path)
                == .object([
                    ("command", .string("/Apps/O \"S\" \\ \u{e9} \u{1F600}")),
                    ("args", .array([.string("mcp"), .string("it's"), .string("plain"), .string("--profile")])),
                    ("list", .array([.string("a"), .string("b")])), ("offset", .array([.number(1), .number(2.5)])),
                    ("enabled", .bool(true)), ("retry", .bool(false)), ("timeout", .number(300)),
                    ("flow", .object([("a", .number(1)), ("b", .array([.string("x"), .string("y")]))])),
                ]))
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        #expect(try document.entryText(at: path) == lines[1...14].joined(separator: "\n") + "\n")
        #expect(try document.entry(at: ["mcp_servers", "missing"]) == nil)
        #expect(try document.entryText(at: ["missing", "osmates"]) == nil)
    }

    @Test func takesHexDigitsAloneInAnEscapeAndOneSignBeforeANumber() throws {
        func read(_ value: String) throws -> ConfigValue? {
            try YAMLDocument("mcp_servers:\n  osmates:\n    v: \(value)\n").entry(at: path)
        }
        #expect(try read(#""\x41\u0042\U00000043""#) == .object([("v", .string("ABC"))]))
        for escape in [#""\x+f""#, #""\x-0""#, #""\u+041""#, #""\U-0000000""#] {
            #expect(try read(escape) == nil, "\(escape)")
        }
        for (text, number) in [("-1", -1.0), ("+1", 1), ("-0x1F", -31), ("+017", 15), ("-0b11", -3)] {
            #expect(try read(text) == .object([("v", .number(number))]), "\(text)")
        }
        for text in ["--1", "+-1", "-+1", "-0x-1", "+0x+1", "-0b-1", "--017", "--.inf"] {
            #expect(try read(text) == .object([("v", .string(text))]), "\(text)")
        }
    }

    @Test func walksOnlyTheLinesItNeeds() throws {
        let text = """
            toolsets:
              # picked by hand
            - web
            system_prompt: |
              First line.
              \tindented, then a tab
            model:
              default: a\tb
              notes:
                - a\tb
            prompt: "first
            mcp_servers:
              osmates: x"
            choices: [one,
            mcp_servers: two,
            three]
            mcp_servers:
              github:
                command: npx
            platforms:
            - cli

            """
        let osmates = ConfigValue.object([("command", .string("/Apps/osmates"))])

        let result = try edited(text) { try $0.setEntry(osmates, at: path) }

        #expect(
            result
                == text.replacing(
                    "    command: npx\n", with: "    command: npx\n  osmates:\n    command: \"/Apps/osmates\"\n"))
        #expect(try YAMLDocument(text).entry(at: path) == nil)
        #expect(try YAMLDocument(result).entry(at: path) == osmates)
    }

    @Test func writesStringsYAMLReads() throws {
        let path = "/Apps/q \"x\" \\ #: -é\t\u{85}\u{2028}\u{2029}\u{FEFF}\u{FFFE}/osmates"
        let value = ConfigValue.object([("command", .string("-" + path))])

        let text = try edited("") { try $0.setEntry(value, at: self.path) }

        #expect(
            text == """
                mcp_servers:
                  osmates:
                    command: "-/Apps/q \\"x\\" \\\\ #: -é\\t\\u0085\\u2028\\u2029\\uFEFF\\uFFFE/osmates"

                """)
        #expect(try YAMLDocument(text).entry(at: self.path) == value)
    }

    @Test(arguments: [
        ("--- x\n", 1),
        ("mcp_servers:\n\t osmates:\n    command: x\n", 2),
        ("model: x\n---\nmcp_servers:\n", 2),
        ("model: x\n...\n", 2),
        ("- a\n- b\n", 1),
        ("mcp_servers: {a: {command: x}}\n", 1),
        ("mcp_servers: &s\n  a: {command: x}\n", 1),
        ("mcp_servers: *s\n", 1),
        ("mcp_servers: !!map\n  a: 1\n", 1),
        ("mcp_servers:\n- a\n", 2),
        ("mcp_servers:\n  osmates: {command: x}\n", 2),
        ("mcp_servers:\n    github: {}\n  osmates: {}\n", 3),
        ("mcp_servers:\n  github: {}\n  [osmates]: {}\n", 3),
        ("mcp_servers: {}\nmcp_servers: {}\n", 2),
        ("mcp_servers:\n  osmates:\n    command: x\n  osmates: {}\n", 4),
        ("mcp_servers:\n  \"osmates: x\n", 2),
        ("mcp_servers:\n  osmates: &a\n    command: x\n", 2),
    ])
    func refusesWhatItCannotEdit(_ text: String, _ line: Int) {
        var document = YAMLDocument(text)
        let error = #expect(throws: SyntaxError.self) {
            try document.setEntry(.bool(true), at: path + ["enabled"])
        }
        #expect(error?.line == line, "\(text)")
        #expect(document.text == text)
    }

    @Test func refusesToDropAnAnchor() throws {
        let text = "mcp_servers:\n  osmates:\n    env: &env\n      A: b\n  other:\n    env: *env\n"
        var document = YAMLDocument(text)

        #expect(throws: SyntaxError.self) { try document.removeEntry(at: path) }
        #expect(throws: SyntaxError.self) { try document.setEntry(entry, at: path) }
        #expect(try document.entry(at: path) == nil)
        #expect(document.text == text)
    }

    @Test func replacesAnEntryItCannotRead() throws {
        let text = "mcp_servers:\n  osmates:\n    command: |\n      /Apps/osmates\n    args: [mcp]\nterminal: y\n"
        #expect(try YAMLDocument(text).entry(at: path) == nil)

        let result = try edited(text) { try $0.setEntry(entry, at: path) }

        #expect(result == "mcp_servers:\n" + rendered + "terminal: y\n")
    }
}
