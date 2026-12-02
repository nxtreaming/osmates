import Foundation
import OSMatesTesting
import Testing

// The release notes in docs/releases and the help in docs/reference, against the reference that `make docs-reference`
// writes from the build. The guide's checks are osmates/docs' (ADR-0214).
@Suite(.timeLimit(.minutes(1))) struct ReferenceTests {
    static let repository = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    struct Page {
        let path: String
        let lines: [String]

        // Each line outside fenced code, with its number.
        var prose: [(number: Int, text: String)] {
            var fenced = false
            return lines.enumerated().compactMap { index, line in
                if line.hasPrefix("```") {
                    fenced.toggle()
                    return nil
                }
                return fenced ? nil : (index + 1, line)
            }
        }

        // Each line of fenced code, joined with the next when it ends with a backslash, with its first line's number.
        var code: [(number: Int, text: String)] {
            var fenced = false
            var result: [(number: Int, text: String)] = []
            var pending: (number: Int, text: String)?
            for (index, line) in lines.enumerated() {
                if line.hasPrefix("```") {
                    fenced.toggle()
                    continue
                }
                guard fenced else { continue }
                let joined = pending.map { ($0.number, $0.text + " " + line) } ?? (index + 1, line)
                if joined.1.hasSuffix("\\") {
                    pending = (joined.0, String(joined.1.dropLast()))
                } else {
                    pending = nil
                    result.append(joined)
                }
            }
            return result
        }

        // Each code span in prose that starts with `osmates `, with its line's number.
        var spans: [(number: Int, text: String)] {
            prose.flatMap { number, line in
                line.matches(of: /`([^`]+)`/).map { String($0.1) }.filter { $0.hasPrefix("osmates ") }.map {
                    (number, $0)
                }
            }
        }

        func at(_ number: Int) -> String {
            "\(path):\(number)"
        }
    }

    static func pages(in folder: String) throws -> [Page] {
        let url = repository.appending(path: folder)
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(atPath: url.path).filter { $0.hasSuffix(".md") }.sorted()
            .map { name in
                let text = try String(contentsOf: url.appending(path: name), encoding: .utf8)
                return Page(path: "\(folder)/\(name)", lines: text.components(separatedBy: "\n"))
            }
    }

    static func releaseNotes() throws -> [Page] {
        try pages(in: "docs/releases")
    }

    static func json(_ path: String) throws -> Any {
        try JSONSerialization.jsonObject(with: Data(contentsOf: repository.appending(path: path)))
    }

    // What a command line may hold, from ToolInfoV0 in docs/reference/cli.json.
    struct Command {
        var subcommands: [String: Command] = [:]
        var defaultSubcommand: String?
        var flags: Set<String> = ["-h", "--help"]
        var options: Set<String> = []
        // The values an option or a positional argument takes, when the reference lists them.
        var values: [String: Set<String>] = [:]
        var positionalValues: [(name: String, values: Set<String>?)] = []
        var positionals = 0
        var takesMorePositionals = false

        init(_ info: [String: Any]) {
            for argument in info["arguments"] as? [[String: Any]] ?? [] {
                let names = (argument["names"] as? [[String: Any]] ?? []).compactMap { name -> String? in
                    guard let text = name["name"] as? String else { return nil }
                    return (name["kind"] as? String == "short" ? "-" : "--") + text
                }
                let allowed = (argument["allValues"] as? [String]).map(Set.init)
                switch argument["kind"] as? String {
                case "flag": flags.formUnion(names)
                case "option":
                    options.formUnion(names)
                    for name in names {
                        values[name] = allowed
                    }
                default:
                    positionals += 1
                    positionalValues.append((argument["valueName"] as? String ?? "an argument", allowed))
                    takesMorePositionals = argument["isRepeating"] as? Bool ?? false
                }
            }
            for subcommand in info["subcommands"] as? [[String: Any]] ?? [] {
                if let name = subcommand["commandName"] as? String {
                    subcommands[name] = Command(subcommand)
                }
            }
            defaultSubcommand = info["defaultSubcommand"] as? String
        }

        func accepts(_ name: String) -> Bool {
            flags.contains(name) || options.contains(name)
        }
    }

    static func cli() throws -> Command {
        let reference = try #require(try json("docs/reference/cli.json") as? [String: Any])
        return Command(try #require(reference["command"] as? [String: Any]))
    }

    static func tools() throws -> Set<String> {
        let reference = try #require(try json("docs/reference/mcp.json") as? [String: Any])
        return Set((reference["tools"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String })
    }

    // A shell line's words: quotes, backslashes and an unquoted # comment, with |, ; and & as words of their own.
    // Nil when a quote is left open.
    static func words(_ line: String) -> [String]? {
        var words: [String] = []
        var word = ""
        var started = false
        var quote: Character?
        var escaped = false
        func finish() {
            if started { words.append(word) }
            word = ""
            started = false
        }
        for character in line {
            if escaped {
                word.append(character)
                escaped = false
            } else if let open = quote {
                if character == open {
                    quote = nil
                } else if character == "\\" && open == "\"" {
                    escaped = true
                } else {
                    word.append(character)
                }
            } else if character == "'" || character == "\"" {
                quote = character
                started = true
            } else if character == "\\" {
                escaped = true
                started = true
            } else if character.isWhitespace {
                finish()
            } else if character == "#" && !started {
                break
            } else if "|;&".contains(character) {
                finish()
                words.append(String(character))
            } else {
                word.append(character)
                started = true
            }
        }
        guard quote == nil else { return nil }
        finish()
        return words
    }

    // The osmates commands of a line: each run of words between |, ; and &, after an optional "$ ", that starts with
    // osmates.
    static func commands(in line: String) -> [[String]]? {
        var text = line.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("$ ") {
            text.removeFirst(2)
        }
        guard let words = words(text) else { return nil }
        return words.split { ["|", ";", "&"].contains($0) }.map(Array.init).filter { $0.first == "osmates" }
    }

    // A word the reader replaces, such as <machine> or "$name".
    static func isPlaceholder(_ word: String) -> Bool {
        (word.hasPrefix("<") && word.hasSuffix(">")) || word.hasPrefix("$")
    }

    static func problem(with value: String, of name: String, in allowed: Set<String>?, at path: [String]) -> String? {
        guard let allowed, !isPlaceholder(value), !allowed.contains(value) else { return nil }
        let command = path.joined(separator: " ")
        return "`\(command)` takes \(allowed.sorted().joined(separator: ", ")) for \(name), not \(value)"
    }

    // Nil when the command line is one osmates takes; otherwise what is wrong with it.
    static func problem(with words: [String], in root: Command) -> String? {
        var command = root
        var path = ["osmates"]
        var positionals = 0
        var index = 1
        while index < words.count {
            let word = words[index]
            index += 1
            if word == "--" {
                break
            }
            if word.hasPrefix("-"), word.count > 1, Double(word) == nil {
                let name = word.hasPrefix("--") ? String(word.prefix { $0 != "=" }) : String(word.prefix(2))
                if !command.accepts(name), positionals == 0, let fallback = command.defaultSubcommand,
                    let subcommand = command.subcommands[fallback], subcommand.accepts(name)
                {
                    command = subcommand
                    path.append(fallback)
                }
                if command.flags.contains(name) {
                    continue
                }
                guard command.options.contains(name) else {
                    return "`\(path.joined(separator: " "))` has no option \(name)"
                }
                let value: String?
                if word.hasPrefix("--"), let equals = word.firstIndex(of: "=") {
                    value = String(word[word.index(after: equals)...])
                } else if name == word {
                    value = index < words.count ? words[index] : nil
                    index += 1
                } else {
                    value = String(word.dropFirst(name.count))
                }
                if let value, let problem = problem(with: value, of: name, in: command.values[name], at: path) {
                    return problem
                }
                continue
            }
            if positionals == 0, let subcommand = command.subcommands[word] {
                command = subcommand
                path.append(word)
                continue
            }
            if positionals == 0, command.positionals == 0, !command.subcommands.isEmpty {
                guard let fallback = command.defaultSubcommand, let subcommand = command.subcommands[fallback] else {
                    return "`\(path.joined(separator: " "))` has no subcommand \(word)"
                }
                command = subcommand
                path.append(fallback)
            }
            positionals += 1
            if positionals > command.positionals, !command.takesMorePositionals {
                return "`\(path.joined(separator: " "))` takes \(command.positionals) arguments, not \(word)"
            }
            let slot = command.positionalValues.dropFirst(positionals - 1).first ?? command.positionalValues.last
            if let slot, let problem = problem(with: word, of: slot.name, in: slot.values, at: path) {
                return problem
            }
        }
        return nil
    }

    @Test func commandsAreInTheReference() throws {
        let root = try Self.cli()
        for page in try Self.releaseNotes() {
            for (number, line) in page.code + page.spans {
                guard let commands = Self.commands(in: line) else {
                    #expect(
                        line.range(of: #"(^|[\s|;&$])osmates\s"#, options: .regularExpression) == nil,
                        "\(page.at(number)): a quote is left open in \(line)")
                    continue
                }
                for command in commands {
                    if let problem = Self.problem(with: command, in: root) {
                        Issue.record("\(page.at(number)): \(problem)")
                    }
                }
            }
        }
    }

    // Apple's image changes size with each release, and the estimate carries the number (ADR-0047 point 9).
    @Test func vmCreateHelpGivesNoMacOSDownloadSize() throws {
        let reference = try #require(try Self.json("docs/reference/cli.json") as? [String: Any])
        func subcommand(_ name: String, of command: [String: Any]?) -> [String: Any]? {
            (command?["subcommands"] as? [[String: Any]])?.first { $0["commandName"] as? String == name }
        }
        let create = subcommand("create", of: subcommand("vm", of: reference["command"] as? [String: Any]))
        let discussion = try #require(create?["discussion"] as? String)
        let sentences = MacOSDownloadWording.sentences(in: discussion)

        #expect(!sentences.isEmpty)
        for sentence in sentences {
            #expect(!MacOSDownloadWording.givesASize(sentence), "\(sentence)")
        }
    }

    @Test func toolNamesAreTools() throws {
        let tools = try Self.tools()
        let prefixes = Set(tools.compactMap { $0.split(separator: "_").first.map(String.init) })
        for page in try Self.releaseNotes() {
            for (number, line) in page.prose {
                for match in line.matches(of: /`([a-z]+)_([a-z0-9_]+)`/) where prefixes.contains(String(match.1)) {
                    let name = "\(match.1)_\(match.2)"
                    #expect(tools.contains(name), "\(page.at(number)): \(name) is not a tool")
                }
            }
        }
    }

    // A page of the site that the reference or docs/releases says exists.
    static func siteLinkProblem(_ link: String, cli: Command, tools: Set<String>) throws -> String? {
        let url = try #require(URL(string: link))
        let parts = url.path.split(separator: "/").map(String.init)
        // `beta` is the private beta's page, which osmates.com serves to testers (ADR-0216).
        // `pricing` is the plans page a refusal for the edition offers (ADR-0164).
        if parts.isEmpty
            || (parts.count == 1 && ["download", "privacy", "terms", "refund", "beta", "pricing"].contains(parts[0]))
        {
            return nil
        }
        switch parts.first {
        // The published schemas, which docs/reference/schemas holds at the same paths (ADR-0130).
        case "schemas":
            let file = repository.appending(path: "docs/reference/" + parts.joined(separator: "/"))
            return FileManager.default.fileExists(atPath: file.path(percentEncoded: false))
                ? nil : "no schema \(url.path)"
        case "changelog" where parts.count == 1:
            guard let version = url.fragment else { return nil }
            let notes = repository.appending(path: "docs/releases/\(version).md")
            return FileManager.default.fileExists(atPath: notes.path) ? nil : "docs/releases/\(version).md is missing"
        case "docs":
            if parts.count >= 2, parts[1] == "cli" {
                var command = cli
                for name in parts.dropFirst(2) {
                    guard let subcommand = command.subcommands[name] else { return "no command \(url.path)" }
                    command = subcommand
                }
                return nil
            }
            if parts.count >= 2, parts[1] == "mcp" {
                guard parts.count <= 3 else { return "no MCP page \(url.path)" }
                return parts.count == 2 || tools.contains(parts[2]) ? nil : "no tool \(parts[2])"
            }
            // A guide's page is osmates/docs', whose pages this repository doesn't list (ADR-0214).
            return parts.count <= 2 ? nil : "no guide \(url.path)"
        default:
            return "no page \(url.path)"
        }
    }

    static let siteLinks: [(link: String, problem: String?)] = [
        ("https://osmates.com/", nil),
        ("https://osmates.com/download", nil),
        ("https://osmates.com/beta", nil),
        ("https://osmates.com/pricing", nil),
        ("https://osmates.com/beta/files", "no page /beta/files"),
        ("https://osmates.com/nope", "no page /nope"),
        ("https://osmates.com/docs/cli/vm/create", nil),
        ("https://osmates.com/docs/cli/vm/nope", "no command /docs/cli/vm/nope"),
        ("https://osmates.com/docs/mcp", nil),
        ("https://osmates.com/docs/mcp/vm_exec", nil),
        ("https://osmates.com/docs/mcp/vm_nope", "no tool vm_nope"),
        ("https://osmates.com/docs/known-issues", nil),
        ("https://osmates.com/docs", nil),
        ("https://osmates.com/docs/known-issues/more", "no guide /docs/known-issues/more"),
        ("https://osmates.com/changelog", nil),
        ("https://osmates.com/schemas/0/mcp/tools/vm_exec/input.json", nil),
        (
            "https://osmates.com/schemas/0/mcp/tools/vm_nope/input.json",
            "no schema /schemas/0/mcp/tools/vm_nope/input.json"
        ),
        ("https://osmates.com/changelog#0.0.0", "docs/releases/0.0.0.md is missing"),
    ]

    // Every branch of the link check, which the pages alone don't reach while docs/releases is empty.
    @Test(arguments: ReferenceTests.siteLinks) func siteLinkProblemsAreTheSitesPages(link: String, problem: String?)
        throws
    {
        let found = try Self.siteLinkProblem(link, cli: try Self.cli(), tools: try Self.tools())

        #expect(found == problem, "\(link)")
    }

    @Test func siteLinksResolve() throws {
        let cli = try Self.cli()
        let tools = try Self.tools()
        for page in try Self.releaseNotes() {
            for (number, line) in page.lines.enumerated() {
                for match in line.matches(of: /https:\/\/osmates\.com[^\s)\]>"'`]*/) {
                    // As GitHub ends a bare link: before the punctuation that closes a sentence.
                    let link = String(match.output.reversed().drop { ".,;:!?".contains($0) }.reversed())
                    let problem = try Self.siteLinkProblem(link, cli: cli, tools: tools)
                    #expect(problem == nil, "\(page.at(number + 1)): \(link): \(problem ?? "")")
                }
            }
        }
    }

    // The site renders Markdown without raw HTML, and GitHub would hide a tag; a placeholder like <machine> goes in
    // code.
    @Test func releaseNotesHaveNoRawHTML() throws {
        for page in try Self.releaseNotes() {
            for (number, line) in page.prose {
                let text = line.replacing(/`[^`]*`/, with: "")
                for match in text.matches(of: /<[A-Za-z\/!?][^>]*>/) {
                    let tag = String(match.output)
                    guard !tag.hasPrefix("<https://"), !tag.hasPrefix("<mailto:") else { continue }
                    Issue.record("\(page.at(number)): raw HTML \(tag)")
                }
            }
        }
    }
}
