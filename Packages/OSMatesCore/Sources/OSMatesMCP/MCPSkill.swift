import CryptoKit
import Foundation

// A skill of the MCP skills extension: its files at skill://<path>/<file>, SKILL.md among them (ADR-0241).
public struct MCPSkill: Sendable {
    public struct File: Sendable {
        public var path: String
        public var text: String
    }

    public let path: String
    public let frontmatter: [String: JSONValue]
    public let files: [File]

    // Nil unless SKILL.md has front matter that names the skill as the last segment of `path` and describes it.
    public init?(path: String, files: [String: String]) {
        guard let skill = files["SKILL.md"], let frontmatter = Self.frontmatter(of: skill),
            frontmatter["name"]?.stringValue == path.split(separator: "/").last.map(String.init),
            frontmatter["description"]?.stringValue != nil
        else { return nil }
        self.path = path
        self.frontmatter = frontmatter
        self.files = files.map { File(path: $0.key, text: $0.value) }.sorted { $0.path < $1.path }
    }

    public var uri: String { uri(of: "SKILL.md") }

    func uri(of file: String) -> String { "skill://\(path)/\(file)" }

    // What skills/list and skills/get give: the front matter, and each file's digest and size, which a client checks
    // what it reads against.
    var entry: JSONValue {
        [
            "uri": .string(uri), "frontmatter": .object(frontmatter),
            "resources": .array(
                files.map { file in
                    let bytes = Data(file.text.utf8)
                    let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
                    return [
                        "uri": .string(uri(of: file.path)), "digest": .string("sha256:\(digest)"),
                        "size": .number(Double(bytes.count)),
                    ]
                }),
        ]
    }

    func contents(of uri: String) -> MCPResourceContents? {
        files.first { self.uri(of: $0.path) == uri }.map { file in
            .text(uri: uri, mimeType: file.path.hasSuffix(".md") ? "text/markdown" : "text/plain", file.text)
        }
    }

    // One `key: <JSON value>` a line between the `---` lines, which YAML reads as the same value; nil otherwise.
    public static func frontmatter(of text: String) -> [String: JSONValue]? {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.first == "---", let end = lines.dropFirst().firstIndex(of: "---") else { return nil }
        var fields: [String: JSONValue] = [:]
        for line in lines[1..<end] {
            guard let match = line.wholeMatch(of: /([a-z][a-z0-9-]*): (.+)/),
                let value = try? JSONDecoder().decode(JSONValue.self, from: Data(match.2.utf8)),
                fields.updateValue(value, forKey: String(match.1)) == nil
            else { return nil }
        }
        return fields
    }
}
