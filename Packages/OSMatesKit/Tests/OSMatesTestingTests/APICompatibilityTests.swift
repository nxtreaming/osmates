import Foundation
import OSMatesTesting
import Testing

// Each rule of ADR-0130 point 12, both ways where it has two.
@Suite struct APICompatibilityTests {
    typealias Class = APICompatibility.Class

    static let version = SemanticVersion(major: 1, minor: 0, patch: 0)

    static func cli(_ arguments: [[String: Any]] = [machine], subcommands: [String] = ["info"]) -> [String: Any] {
        [
            "command": [
                "commandName": "osmates", "arguments": [],
                "subcommands": subcommands.map { ["commandName": $0, "arguments": arguments] as [String: Any] },
            ] as [String: Any]
        ]
    }

    static var machine: [String: Any] { ["kind": "positional", "isOptional": false, "valueName": "machine"] }

    static func option(_ name: String, optional: Bool = true, values: [String]? = nil, defaultValue: String? = nil)
        -> [String: Any]
    {
        var option: [String: Any] = [
            "kind": "option", "isOptional": optional, "preferredName": ["kind": "long", "name": name],
        ]
        option["allValues"] = values
        option["defaultValue"] = defaultValue
        return option
    }

    static func tool(
        _ name: String = "vm_info", profiles: [String] = ["full"], task: String = "forbidden",
        annotations: [String: Any] = [:], input: [String: Any] = ["type": "object"]
    ) -> [String: Any] {
        ["name": name, "profiles": profiles, "taskSupport": task, "annotations": annotations, "inputSchema": input]
    }

    static func reference(
        cli: [String: Any] = cli(), tools: [[String: Any]] = [tool()], resources: [[String: Any]] = [],
        api: [String: Any] = [:]
    ) throws -> APIReference {
        try APIReference(
            version: version, cli: cli, mcp: ["tools": tools, "resourceTemplates": resources], api: api)
    }

    static func changes(_ old: APIReference, _ new: APIReference) -> [Class] {
        APICompatibility.changes(from: old, to: new).map(\.kind)
    }

    static func schema(_ old: [String: Any], _ new: [String: Any], _ direction: APIReference.Direction) throws
        -> [Class]
    {
        var before = try reference()
        before.collect(schema: old, key: "schema", direction: direction)
        var after = try reference()
        after.collect(schema: new, key: "schema", direction: direction)
        return changes(before, after)
    }

    static func object(_ properties: [String: Any], required: [String] = []) -> [String: Any] {
        ["type": "object", "properties": properties, "required": required]
    }

    static var text: [String: Any] { ["type": "string"] }

    @Test func commandsBothWays() throws {
        let one = try Self.reference(cli: Self.cli(subcommands: ["info"]))
        let two = try Self.reference(cli: Self.cli(subcommands: ["info", "list"]))
        #expect(Self.changes(two, one) == [.breaking], "a removed command and its arguments count once")
        #expect(Self.changes(one, two) == [.addition])
    }

    @Test func optionsAndArguments() throws {
        let base = try Self.reference(cli: Self.cli([Self.machine]))
        let withOption = try Self.reference(cli: Self.cli([Self.machine, Self.option("json")]))
        let withRequired = try Self.reference(cli: Self.cli([Self.machine, Self.option("user", optional: false)]))
        #expect(Self.changes(withOption, base) == [.breaking])
        #expect(Self.changes(base, withOption) == [.addition])
        #expect(Self.changes(base, withRequired) == [.breaking])
        let optional = try Self.reference(cli: Self.cli([Self.machine, Self.option("user")]))
        #expect(Self.changes(optional, withRequired) == [.breaking])
        #expect(Self.changes(withRequired, optional) == [.addition])
    }

    @Test func valueSetsAndDefaults() throws {
        let two = try Self.reference(cli: Self.cli([Self.option("arch", values: ["arm64", "x64"])]))
        let one = try Self.reference(cli: Self.cli([Self.option("arch", values: ["arm64"])]))
        #expect(Self.changes(two, one) == [.breaking])
        #expect(Self.changes(one, two) == [.addition])
        let a = try Self.reference(cli: Self.cli([Self.option("last", defaultValue: "1d")]))
        let b = try Self.reference(cli: Self.cli([Self.option("last", defaultValue: "2d")]))
        #expect(Self.changes(a, b) == [.other])
    }

    @Test func toolsProfilesTasksAndAnnotations() throws {
        let one = try Self.reference(tools: [Self.tool(input: Self.object(["vm": Self.text], required: ["vm"]))])
        let none = try Self.reference(tools: [])
        #expect(Self.changes(one, none) == [.breaking], "a removed tool and its arguments count once")
        #expect(Self.changes(none, one) == [.addition])
        let wider = try Self.reference(tools: [Self.tool(profiles: ["operator", "full"])])
        let full = try Self.reference(tools: [Self.tool()])
        #expect(Self.changes(wider, full) == [.breaking])
        #expect(Self.changes(full, wider) == [.addition])
        let tasks = try Self.reference(tools: [Self.tool(task: "optional")])
        #expect(Self.changes(tasks, full) == [.breaking])
        #expect(Self.changes(full, tasks) == [.addition])
        let readOnly = try Self.reference(tools: [Self.tool(annotations: ["readOnlyHint": true])])
        let writes = try Self.reference(tools: [Self.tool(annotations: ["readOnlyHint": false])])
        #expect(Self.changes(readOnly, writes) == [.other])
    }

    @Test func resourceTemplates() throws {
        let json = try Self.reference(resources: [
            ["uriTemplate": "osmates://{vm}/info", "mimeType": "application/json"]
        ])
        let png = try Self.reference(resources: [["uriTemplate": "osmates://{vm}/info", "mimeType": "image/png"]])
        let none = try Self.reference()
        #expect(Self.changes(json, none) == [.breaking])
        #expect(Self.changes(none, json) == [.addition])
        #expect(Self.changes(json, png) == [.breaking])
    }

    @Test func statusesCodesKindsAndForms() throws {
        func api(statuses: [(String, Int)], commands: [[String: Any]], codes: [String], kinds: [String]) -> [String:
            Any]
        {
            [
                "cli": [
                    "exitStatuses": statuses.map { ["name": $0.0, "from": $0.1, "to": $0.1] },
                    "commonExitStatuses": statuses.map(\.0), "commands": commands,
                ] as [String: Any],
                "errorCodes": codes, "errorKinds": kinds,
            ]
        }
        let exec: [String: Any] = ["command": "info", "form": "value", "exitStatuses": ["program"]]
        let base = try Self.reference(
            api: api(statuses: [("success", 0)], commands: [exec], codes: ["noSuchMachine"], kinds: ["failed"]))
        let more = try Self.reference(
            api: api(
                statuses: [("success", 0), ("usage", 64)], commands: [exec], codes: ["noSuchMachine", "jobCancelled"],
                kinds: ["failed", "temporary"]))
        #expect(Self.changes(more, base).filter { $0 == .breaking }.count == 3, "a status, a code and a kind")
        #expect(Self.changes(base, more).allSatisfy { $0 == .addition })
        let renumbered = try Self.reference(
            api: api(statuses: [("success", 1)], commands: [exec], codes: ["noSuchMachine"], kinds: ["failed"]))
        #expect(Self.changes(base, renumbered) == [.breaking])
        var lines = exec
        lines["form"] = "lines"
        lines["exitStatuses"] = [String]()
        let changed = try Self.reference(
            api: api(statuses: [("success", 0)], commands: [lines], codes: ["noSuchMachine"], kinds: ["failed"]))
        #expect(Self.changes(base, changed) == [.breaking, .breaking], "a form, and a command's status")
        #expect(Self.changes(changed, base) == [.addition, .breaking])
    }

    @Test func inputProperties() throws {
        let one = Self.object(["vm": Self.text], required: ["vm"])
        let optional = Self.object(["vm": Self.text, "wait": Self.text], required: ["vm"])
        let required = Self.object(["vm": Self.text, "wait": Self.text], required: ["vm", "wait"])
        #expect(try Self.schema(optional, one, .input) == [.breaking])
        #expect(try Self.schema(one, optional, .input) == [.addition])
        #expect(try Self.schema(one, required, .input) == [.breaking])
        #expect(try Self.schema(optional, required, .input) == [.breaking])
        #expect(try Self.schema(required, optional, .input) == [.addition])
    }

    @Test func outputProperties() throws {
        let one = Self.object(["state": Self.text], required: ["state"])
        let optional = Self.object(["state": Self.text, "job": Self.text], required: ["state"])
        let required = Self.object(["state": Self.text, "job": Self.text], required: ["state", "job"])
        #expect(try Self.schema(optional, one, .output) == [.breaking])
        #expect(try Self.schema(one, optional, .output) == [.addition])
        #expect(try Self.schema(one, required, .output) == [.breaking])
        #expect(try Self.schema(required, optional, .output) == [.breaking], "made optional")
        #expect(try Self.schema(optional, required, .output) == [.breaking], "made required")
    }

    @Test func enumValuesAndCasesBothWays() throws {
        let two: [String: Any] = ["type": "string", "enum": ["failed", "temporary"]]
        let one: [String: Any] = ["type": "string", "enum": ["failed"]]
        for direction in [APIReference.Direction.input, .output] {
            #expect(try Self.schema(two, one, direction) == [.breaking])
            #expect(try Self.schema(one, two, direction) == [.addition])
        }
        let cases = { (names: [String]) -> [String: Any] in
            ["oneOf": names.map { Self.object([$0: ["type": "object"]], required: [$0]) }]
        }
        #expect(try Self.schema(cases(["running", "stopped"]), cases(["running"]), .output) == [.breaking])
        #expect(try Self.schema(cases(["running"]), cases(["running", "stopped"]), .output) == [.addition])
    }

    // A titled anyOf branch keeps its key wherever it sits, so a job result added before another is an addition.
    @Test func anyOfBranchesByTitle() throws {
        let branch = { (title: String, field: String) -> [String: Any] in
            Self.object([field: Self.text], required: [field]).merging(["title": title]) { $1 }
        }
        let two: [String: Any] = ["type": "object", "anyOf": [branch("running", "job"), branch("machine", "name")]]
        let three: [String: Any] = [
            "type": "object",
            "anyOf": [branch("running", "job"), branch("deleted", "creation"), branch("machine", "name")],
        ]
        #expect(try Self.schema(two, three, .output) == [.addition])
        #expect(try Self.schema(three, two, .output) == [.breaking])
    }

    @Test func boundsNarrowOrWiden() throws {
        let wide: [String: Any] = ["type": "integer", "minimum": 0, "maximum": 300]
        let narrow: [String: Any] = ["type": "integer", "minimum": 1, "maximum": 60]
        #expect(try Self.schema(wide, narrow, .input) == [.breaking, .breaking])
        #expect(try Self.schema(narrow, wide, .input) == [.addition, .addition])
        #expect(try Self.schema(["type": "integer"], narrow, .input) == [.breaking, .breaking])
    }

    @Test func typesAndFormats() throws {
        #expect(try Self.schema(Self.text, ["type": "integer"], .output) == [.breaking])
        #expect(try Self.schema(Self.text, ["type": "string", "format": "uuid"], .input) == [.breaking])
    }

    @Test func wordsAndDefinitionNamesAreNoChange() throws {
        let described: [String: Any] = ["type": "string", "description": "The machine."]
        let reworded: [String: Any] = ["type": "string", "description": "The machine's name."]
        #expect(try Self.schema(described, reworded, .input).isEmpty)
        let before: [String: Any] = [
            "$ref": "#/$defs/Status", "$defs": ["Status": Self.object(["state": Self.text], required: ["state"])],
        ]
        let after: [String: Any] = [
            "$ref": "#/$defs/MachineStatus",
            "$defs": ["MachineStatus": Self.object(["state": Self.text], required: ["state"])],
        ]
        #expect(try Self.schema(before, after, .output).isEmpty)
    }

    // api.json names each output's schema file: a command's and its alternative's, each tool's, both error objects and
    // the resources'.
    @Test func outputsReadFromTheirFiles() throws {
        let info = Self.object(["name": Self.text, "state": Self.text], required: ["name", "state"])
        let job = Self.object(["job": Self.text], required: ["job"])
        func reference(_ schemas: [String: [String: Any]], alternative: Bool = true) throws -> APIReference {
            var command: [String: Any] = [
                "command": "info", "exitStatuses": [String](), "form": "value", "output": "schemas/1/cli/info.json",
            ]
            if alternative {
                command["alternative"] = ["flag": "detach", "output": "schemas/1/cli/info.detach.json"]
            }
            let api: [String: Any] = [
                "cli": ["commands": [command], "error": "schemas/1/cli/error.json"],
                "mcp": [
                    "tools": [["name": "vm_info", "output": "schemas/1/mcp/tools/vm_info/output.json"]],
                    "error": "schemas/1/mcp/error.json",
                    "resources": [
                        ["uriTemplate": "osmates://{vm}/info", "schema": "schemas/1/mcp/resources/info.json"]
                    ],
                ],
                "files": [
                    [
                        "name": "egress-log", "path": "~/Egress/<machine id>.jsonl", "form": "lines",
                        "schema": "schemas/1/files/egress-log.json",
                    ]
                ],
            ]
            return try APIReference(
                version: Self.version, cli: Self.cli(), mcp: ["tools": [Self.tool()], "resourceTemplates": []],
                api: api, schemas: schemas)
        }
        let paths = [
            "schemas/1/cli/info.json", "schemas/1/cli/info.detach.json", "schemas/1/cli/error.json",
            "schemas/1/mcp/tools/vm_info/output.json", "schemas/1/mcp/error.json", "schemas/1/mcp/resources/info.json",
            "schemas/1/files/egress-log.json",
        ]
        let base = Dictionary(uniqueKeysWithValues: paths.map { ($0, $0.hasSuffix("detach.json") ? job : info) })
        let before = try reference(base)
        #expect(Self.changes(before, try reference(base, alternative: false)) == [.breaking])
        for path in paths {
            var fewer = base[path] ?? [:]
            var properties = fewer["properties"] as? [String: Any] ?? [:]
            let dropped = properties.keys.sorted().last ?? ""
            properties.removeValue(forKey: dropped)
            fewer["properties"] = properties
            fewer["required"] = (fewer["required"] as? [String] ?? []).filter { $0 != dropped }
            var more = base[path] ?? [:]
            more["properties"] = (more["properties"] as? [String: Any] ?? [:]).merging(["note": Self.text]) { $1 }
            #expect(Self.changes(before, try reference(base.merging([path: fewer]) { $1 })) == [.breaking], "\(path)")
            #expect(Self.changes(before, try reference(base.merging([path: more]) { $1 })) == [.addition], "\(path)")
        }
    }

    @Test func recursionStopsAtItsFirstRepeat() throws {
        let tree: [String: Any] = [
            "$ref": "#/$defs/Element",
            "$defs": [
                "Element": Self.object(["children": ["type": "array", "items": ["$ref": "#/$defs/Element"]]])
            ],
        ]
        var reference = try Self.reference()
        reference.collect(schema: tree, key: "schema", direction: .output)
        #expect(reference.facts["schema.children[]"] != nil)
        #expect(reference.facts["schema.children[].children"] == nil)
    }

    @Test func versionsReadFromTheXcconfig() {
        #expect(SemanticVersion(xcconfig: "// x\nMARKETING_VERSION = 0.1.0\n") == SemanticVersion("0.1.0"))
        #expect(SemanticVersion("1.0") == nil && SemanticVersion("1.0.0-beta.1") == nil)
        #expect(SemanticVersion("1.10.0")! > SemanticVersion("1.9.9")!)
    }
}
