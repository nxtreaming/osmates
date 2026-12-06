import Foundation
import OSMatesTesting
import Testing

// Every schema docs/reference publishes keeps the shapes ADR-0169 decided: labels for values, a name for a case
// without values, durations in milliseconds named without a unit, and camelCase keys in what OSMates writes.
@Suite struct PublishedShapesTests {
    struct Property {
        var file: String
        var path: String
        var name: String
        var schema: [String: Any]
    }

    static let schemas = APIBaselineTests.repository.appending(path: "docs/reference/schemas")

    // ATIF v1.6 names its own fields; OSMates' part is under `extra` (ADR-0101). A Mac's report to its team takes the
    // names of the account's `/v2` API, which receives it, in its file and wherever a command prints it (ADR-0239).
    static let foreignNames = ["cli/recordings/show.json", "files/team-mac-report.json"]
    static let foreignDefinitions = ["/$defs/TeamMacReport"]

    static func isForeign(_ property: Property) -> Bool {
        foreignDefinitions.contains { property.path == $0 || property.path.hasPrefix($0 + ".") }
    }

    // Each file by its path below its major's folder, as `cli/vm/info.json`.
    static func files() throws -> [(path: String, schema: [String: Any])] {
        let paths = try FileManager.default.subpathsOfDirectory(atPath: schemas.path(percentEncoded: false))
            .filter { $0.hasSuffix(".json") }.sorted()
        #expect(!paths.isEmpty)
        return try paths.map { path in
            let data = try Data(contentsOf: schemas.appending(path: path))
            let below = path.split(separator: "/").dropFirst().joined(separator: "/")
            return (below, try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any]))
        }
    }

    // A tool's input is what an agent writes, in the vocabularies the input tools take.
    static func isOutput(_ path: String) -> Bool {
        !path.hasSuffix("/input.json")
    }

    static func properties(of node: Any, file: String, path: String = "") -> [Property] {
        switch node {
        case let object as [String: Any]:
            var found: [Property] = []
            for (key, value) in object {
                if key == "properties", let members = value as? [String: Any] {
                    for (name, member) in members {
                        found.append(
                            Property(file: file, path: path, name: name, schema: member as? [String: Any] ?? [:]))
                        found += properties(of: member, file: file, path: "\(path).\(name)")
                    }
                } else {
                    found += properties(of: value, file: file, path: "\(path)/\(key)")
                }
            }
            return found
        case let array as [Any]:
            return array.flatMap { properties(of: $0, file: file, path: path) }
        default:
            return []
        }
    }

    static func definition(_ schema: [String: Any], in document: [String: Any]) -> [String: Any] {
        guard let ref = schema["$ref"] as? String, ref.hasPrefix("#/$defs/") else { return schema }
        let definitions = document["$defs"] as? [String: Any] ?? [:]
        return definitions[String(ref.dropFirst("#/$defs/".count))] as? [String: Any] ?? schema
    }

    static func branches(of node: Any) -> [[String: Any]] {
        switch node {
        case let object as [String: Any]:
            (object["oneOf"] as? [[String: Any]] ?? []) + object.values.flatMap(branches(of:))
        case let array as [Any]:
            array.flatMap(branches(of:))
        default:
            []
        }
    }

    @Test func noPositionalKey() throws {
        for (file, schema) in try Self.files() {
            let positional = Self.properties(of: schema, file: file).filter { $0.name.wholeMatch(of: /_[0-9]+/) != nil }
            #expect(positional.isEmpty, "\(file): \(positional.map { $0.path + "." + $0.name })")
        }
    }

    // A case without values is its name, never an object that holds nothing.
    @Test func aCaseWithoutValuesIsItsName() throws {
        for (file, schema) in try Self.files() {
            for branch in Self.branches(of: schema) {
                guard let members = branch["properties"] as? [String: Any], members.count == 1,
                    let (name, value) = members.first, let held = value as? [String: Any]
                else { continue }
                let resolved = Self.definition(held, in: schema)
                let empty =
                    resolved["type"] as? String == "object" && resolved["properties"] == nil
                    && resolved["additionalProperties"] == nil && resolved["oneOf"] == nil
                    && resolved["anyOf"] == nil
                #expect(!empty, "\(file): the case \(name) is an empty object")
            }
        }
    }

    // A duration is `Milliseconds`, an integer named for what it measures (`elapsed`), as most were.
    @Test func millisecondsTakeNoUnitInTheName() throws {
        for (file, schema) in try Self.files() where Self.isOutput(file) {
            for property in Self.properties(of: schema, file: file) {
                let unit = property.name.wholeMatch(of: /.*(_ms|Ms|Millis|Milliseconds|milliseconds)/) != nil
                #expect(!unit, "\(file): \(property.path).\(property.name) names its unit")
            }
            if let milliseconds = (schema["$defs"] as? [String: Any])?["Milliseconds"] as? [String: Any] {
                #expect(milliseconds["type"] as? String == "integer", "\(file)")
            }
        }
    }

    @Test func outputKeysAreCamelCase() throws {
        for (file, schema) in try Self.files() where Self.isOutput(file) && !Self.foreignNames.contains(file) {
            let other = Self.properties(of: schema, file: file).filter {
                $0.name.wholeMatch(of: /[a-z][A-Za-z0-9]*/) == nil && !Self.isForeign($0)
            }
            #expect(other.isEmpty, "\(file): \(other.map { $0.path + "." + $0.name })")
        }
    }
}
