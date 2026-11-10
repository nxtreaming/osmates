import Foundation

// Facts keyed as the API nests, so a removed command or tool counts once (ADR-0130 point 12).
public struct APIReference: Sendable {
    public enum Direction: Hashable, Sendable {
        case input, output
    }

    public struct Argument: Hashable, Sendable {
        public var kind: String
        public var optional: Bool
        public var repeating: Bool
        public var values: Set<String>?
        public var defaultValue: String?
    }

    // A oneOf or anyOf branch is a variant, which may come and go as an enum's value does.
    public struct Node: Hashable, Sendable {
        public var types: [String]
        public var format: String?
        public var values: Set<String>?
        public var required: Bool
        public var isVariant: Bool
        public var bounds: [String: Double]
        public var defaultValue: String?
    }

    public enum Fact: Hashable, Sendable {
        // Removing it breaks, adding it is an addition.
        case present
        // Any change breaks: a form, a resource's MIME type, an exit status's numbers.
        case value(String)
        // Any change is other: a default subcommand, an annotation.
        case other(String)
        case taskSupport(String)
        case argument(Argument)
        case node(Node, Direction)
    }

    public var version: SemanticVersion
    public var facts: [String: Fact] = [:]
    // Schema properties named `_<n>`, Swift's positional keys, which 1.0.0 cannot ship with.
    public var positionalKeys: [String] = []

    public enum Failure: Error, CustomStringConvertible {
        case unreadable(String)

        public var description: String {
            switch self {
            case .unreadable(let what): "\(what) is not what docs-reference.sh writes"
            }
        }
    }

    // A checkout's docs/reference and Configs/Shared.xcconfig, or a baseline unpacked from a release's tag; `version`
    // reads the reference as that release's instead.
    public init(root: URL, version: SemanticVersion? = nil) throws {
        let reference = root.appending(path: "docs/reference")
        let xcconfig = try String(contentsOf: root.appending(path: "Configs/Shared.xcconfig"), encoding: .utf8)
        guard let version = version ?? SemanticVersion(xcconfig: xcconfig) else {
            throw Failure.unreadable("MARKETING_VERSION")
        }
        let file = reference.appending(path: "api.json")
        let api =
            FileManager.default.fileExists(atPath: file.path(percentEncoded: false))
            ? try Self.object(try Data(contentsOf: file), "api.json") : [:]
        var schemas: [String: [String: Any]] = [:]
        for path in Self.schemaPaths(in: api) {
            schemas[path] = try Self.object(try Data(contentsOf: reference.appending(path: path)), path)
        }
        try self.init(
            version: version, cli: Self.object(try Data(contentsOf: reference.appending(path: "cli.json")), "cli.json"),
            mcp: Self.object(try Data(contentsOf: reference.appending(path: "mcp.json")), "mcp.json"), api: api,
            schemas: schemas)
    }

    // The schema files api.json names, by their paths under docs/reference.
    static func schemaPaths(in value: Any) -> Set<String> {
        switch value {
        case let object as [String: Any]: object.values.reduce(into: []) { $0.formUnion(schemaPaths(in: $1)) }
        case let array as [Any]: array.reduce(into: []) { $0.formUnion(schemaPaths(in: $1)) }
        case let text as String where text.hasPrefix("schemas/") && text.hasSuffix(".json"): [text]
        default: []
        }
    }

    // `schemas` holds the files api.json names, as the outputs, the error objects and the resources (ADR-0130).
    public init(
        version: SemanticVersion, cli: [String: Any], mcp: [String: Any], api: [String: Any],
        schemas: [String: [String: Any]] = [:]
    ) throws {
        self.version = version
        guard let command = cli["command"] as? [String: Any] else { throw Failure.unreadable("cli.json") }
        collect(command: command, path: ["cli"])
        for tool in mcp["tools"] as? [[String: Any]] ?? [] {
            guard let name = tool["name"] as? String else { throw Failure.unreadable("mcp.json") }
            let key = "mcp tool \(name)"
            facts[key] = .present
            for profile in tool["profiles"] as? [String] ?? [] {
                facts["\(key) profile \(profile)"] = .present
            }
            facts["\(key) taskSupport"] = .taskSupport(tool["taskSupport"] as? String ?? "forbidden")
            for (hint, value) in tool["annotations"] as? [String: Any] ?? [:] {
                facts["\(key) annotation \(hint)"] = .other(Self.text(value))
            }
            if let input = tool["inputSchema"] as? [String: Any] {
                collect(schema: input, key: "\(key) input", direction: .input)
            }
        }
        for template in mcp["resourceTemplates"] as? [[String: Any]] ?? [] {
            guard let uri = template["uriTemplate"] as? String else { continue }
            facts["mcp resource \(uri)"] = .value(template["mimeType"] as? String ?? "")
        }
        let reference = api["cli"] as? [String: Any] ?? [:]
        for status in reference["exitStatuses"] as? [[String: Any]] ?? [] {
            guard let name = status["name"] as? String else { continue }
            facts["exit status \(name)"] = .value(
                "\(Self.text(status["from"] ?? ""))...\(Self.text(status["to"] ?? ""))")
        }
        for name in reference["commonExitStatuses"] as? [String] ?? [] {
            facts["exit status \(name) common"] = .present
        }
        for entry in reference["commands"] as? [[String: Any]] ?? [] {
            guard let command = entry["command"] as? String else { continue }
            let key = (["cli"] + command.split(separator: " ").map(String.init)).joined(separator: " ")
            if let form = entry["form"] as? String {
                facts["\(key) form"] = .value(form)
            }
            for status in entry["exitStatuses"] as? [String] ?? [] {
                facts["\(key) exitStatus \(status)"] = .present
            }
            if let path = entry["output"] as? String, let schema = schemas[path] {
                collect(schema: schema, key: "\(key) output", direction: .output)
            }
            if let alternative = entry["alternative"] as? [String: Any], let flag = alternative["flag"] as? String,
                let path = alternative["output"] as? String, let schema = schemas[path]
            {
                collect(schema: schema, key: "\(key) --\(flag) output", direction: .output)
            }
        }
        if let path = reference["error"] as? String, let schema = schemas[path] {
            collect(schema: schema, key: "cli error", direction: .output)
        }
        let tools = api["mcp"] as? [String: Any] ?? [:]
        for tool in tools["tools"] as? [[String: Any]] ?? [] {
            if let name = tool["name"] as? String, let path = tool["output"] as? String, let schema = schemas[path] {
                collect(schema: schema, key: "mcp tool \(name) output", direction: .output)
            }
        }
        if let path = tools["error"] as? String, let schema = schemas[path] {
            collect(schema: schema, key: "mcp error", direction: .output)
        }
        for resource in tools["resources"] as? [[String: Any]] ?? [] {
            if let uri = resource["uriTemplate"] as? String, let path = resource["schema"] as? String,
                let schema = schemas[path]
            {
                collect(schema: schema, key: "mcp resource \(uri) schema", direction: .output)
            }
        }
        for file in api["files"] as? [[String: Any]] ?? [] {
            guard let name = file["name"] as? String else { continue }
            facts["file \(name) path"] = .value(file["path"] as? String ?? "")
            facts["file \(name) form"] = .value(file["form"] as? String ?? "")
            if let path = file["schema"] as? String, let schema = schemas[path] {
                collect(schema: schema, key: "file \(name) schema", direction: .output)
            }
        }
        for code in api["errorCodes"] as? [String] ?? [] {
            facts["error code \(code)"] = .present
        }
        for kind in api["errorKinds"] as? [String] ?? [] {
            facts["error kind \(kind)"] = .present
        }
    }

    static func object(_ data: Data, _ name: String) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Failure.unreadable(name)
        }
        return object
    }

    static func text(_ value: Any) -> String {
        guard JSONSerialization.isValidJSONObject([value]),
            let data = try? JSONSerialization.data(withJSONObject: [value], options: [.sortedKeys, .fragmentsAllowed])
        else { return "\(value)" }
        return String(String(decoding: data, as: UTF8.self).dropFirst().dropLast())
    }

    private mutating func collect(command: [String: Any], path: [String]) {
        let key = path.joined(separator: " ")
        facts[key] = .present
        if let name = command["defaultSubcommand"] as? String {
            facts["\(key) defaultSubcommand"] = .other(name)
        }
        for argument in command["arguments"] as? [[String: Any]] ?? [] where argument["shouldDisplay"] as? Bool != false
        {
            let name: String
            if let preferred = argument["preferredName"] as? [String: Any], let text = preferred["name"] as? String {
                name = (preferred["kind"] as? String == "short" ? "-" : "--") + text
            } else {
                name = "<\(argument["valueName"] as? String ?? "value")>"
            }
            facts["\(key) \(name)"] = .argument(
                Argument(
                    kind: argument["kind"] as? String ?? "",
                    optional: argument["isOptional"] as? Bool ?? true,
                    repeating: argument["isRepeating"] as? Bool ?? false,
                    values: (argument["allValues"] as? [String]).map(Set.init),
                    defaultValue: argument["defaultValue"] as? String))
        }
        for subcommand in command["subcommands"] as? [[String: Any]] ?? [] {
            guard let name = subcommand["commandName"] as? String else { continue }
            collect(command: subcommand, path: path + [name])
        }
    }

    // Paths: `.name` a property, `[]` items, `{}` map values, `<case>` a oneOf branch by its one key or, for a case
    // without values, its one value, `|title` an anyOf branch, or `|n` for one without a title.
    public mutating func collect(schema: [String: Any], key: String, direction: Direction) {
        let definitions = schema["$defs"] as? [String: Any] ?? [:]
        walk(
            schema, at: key, required: false, isVariant: false, definitions: definitions, seen: [], direction: direction
        )
    }

    private mutating func walk(
        _ node: [String: Any], at path: String, required: Bool, isVariant: Bool, definitions: [String: Any],
        seen: Set<String>, direction: Direction
    ) {
        var node = node
        var seen = seen
        // A $defs name is no API, so a repeat is a $ref leaf by any name.
        if let ref = node["$ref"] as? String {
            let name = String(ref.split(separator: "/").last ?? "")
            guard !seen.contains(name), let target = definitions[name] as? [String: Any] else {
                facts[path] = .node(
                    Node(
                        types: ["$ref"], format: nil, values: nil, required: required, isVariant: isVariant,
                        bounds: [:], defaultValue: nil), direction)
                return
            }
            seen.insert(name)
            node = target.merging(node.filter { $0.key != "$ref" }) { _, own in own }
        }
        let types = (node["type"] as? [String]) ?? (node["type"] as? String).map { [$0] } ?? []
        let values =
            (node["enum"] as? [Any]).map { Set($0.map(Self.text)) } ?? node["const"].map { Set([Self.text($0)]) }
        var bounds: [String: Double] = [:]
        for name in [
            "minimum", "maximum", "exclusiveMinimum", "exclusiveMaximum", "minLength", "maxLength", "minItems",
            "maxItems",
        ] {
            if let bound = node[name] as? NSNumber {
                bounds[name] = bound.doubleValue
            }
        }
        facts[path] = .node(
            Node(
                types: types.sorted(), format: node["format"] as? String, values: values, required: required,
                isVariant: isVariant, bounds: bounds, defaultValue: node["default"].map(Self.text)), direction)
        let requiredNames = Set(node["required"] as? [String] ?? [])
        for (name, child) in node["properties"] as? [String: Any] ?? [:] {
            if name.wholeMatch(of: /_[0-9]+/) != nil {
                positionalKeys.append("\(path).\(name)")
            }
            guard let child = child as? [String: Any] else { continue }
            walk(
                child, at: "\(path).\(name)", required: requiredNames.contains(name), isVariant: false,
                definitions: definitions, seen: seen, direction: direction)
        }
        if let items = node["items"] as? [String: Any] {
            walk(
                items, at: "\(path)[]", required: true, isVariant: false, definitions: definitions, seen: seen,
                direction: direction)
        }
        if let values = node["additionalProperties"] as? [String: Any] {
            walk(
                values, at: "\(path){}", required: false, isVariant: false, definitions: definitions, seen: seen,
                direction: direction)
        }
        for (index, branch) in (node["oneOf"] as? [[String: Any]] ?? []).enumerated() {
            let names = (branch["properties"] as? [String: Any]).map { Array($0.keys) } ?? []
            let values = branch["enum"] as? [Any] ?? []
            let name =
                names.count == 1 ? names[0] : values.count == 1 ? Self.text(values[0]) : String(index)
            walk(
                branch, at: "\(path)<\(name)>", required: true, isVariant: true, definitions: definitions, seen: seen,
                direction: direction)
        }
        for (index, branch) in (node["anyOf"] as? [[String: Any]] ?? []).enumerated() {
            let name = branch["title"] as? String ?? String(index)
            walk(
                branch, at: "\(path)|\(name)", required: true, isVariant: true, definitions: definitions, seen: seen,
                direction: direction)
        }
    }
}
