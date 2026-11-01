import Foundation
import OSMatesAPI
import OSMatesTesting
import Testing

// The validator every MCP test result and every --json output of the integration suites goes through (ADR-0130).
@Suite struct SchemaValidatorTests {
    static let item = JSONSchema.object(["name": .string, "size": .unsigned], required: ["name"])

    static var schema: JSONSchema {
        var schema = JSONSchema.object(
            [
                "items": .array(.ref("Item")), "tags": .array(.string, unique: true),
                "kind": .enumeration(["a", "b"]), "counts": .map(.integer, keys: .enumeration(["x", "y"])),
                "flag": .boolean, "ratio": .number,
                "case": .oneOf([
                    .object(["on": .object()], required: ["on"]), .object(["off": .object()], required: ["off"]),
                ]),
                "either": .anyOf([.object(["job": .string], required: ["job"]), .ref("Item")]),
            ], required: ["items"])
        schema.definitions = ["Item": item]
        return schema
    }

    static func violations(_ json: String, _ mode: SchemaValidator.Mode = .strict, schema: JSONSchema = schema) throws
        -> [SchemaValidator.Violation]
    {
        try SchemaValidator(schema).violations(of: Data(json.utf8), mode: mode)
    }

    @Test func aValueThatFitsPasses() throws {
        let json = """
            {"items": [{"name": "a", "size": 3}], "tags": ["x"], "kind": "a", "counts": {"x": 1}, "flag": true,
             "ratio": 0.5, "case": {"on": {}}, "either": {"job": "job-1"}}
            """
        #expect(try Self.violations(json).isEmpty)
    }

    @Test func eachKeywordFails() throws {
        #expect(try Self.violations(#"{}"#).map(\.description) == ["$: items is missing"])
        #expect(try Self.violations(#"{"items": [{"name": 3}]}"#).map(\.path) == ["$.items[0].name"])
        #expect(try Self.violations(#"{"items": [{"name": "a", "size": -1}]}"#).map(\.path) == ["$.items[0].size"])
        #expect(try Self.violations(#"{"items": [{"name": "a", "size": 1.5}]}"#).count == 1)
        #expect(try Self.violations(#"{"items": [], "tags": ["x", "x"]}"#).map(\.path) == ["$.tags"])
        #expect(try Self.violations(#"{"items": [], "kind": "c"}"#).map(\.path) == ["$.kind"])
        #expect(try Self.violations(#"{"items": [], "counts": {"z": 1}}"#).map(\.path) == ["$.counts.z"])
        #expect(try Self.violations(#"{"items": [], "flag": 1}"#).map(\.path) == ["$.flag"])
        #expect(try Self.violations(#"{"items": [], "ratio": true}"#).map(\.path) == ["$.ratio"])
        var bounded = JSONSchema.array(.integer)
        bounded.minItems = 2
        bounded.maxItems = 2
        #expect(try Self.violations("[1]", schema: bounded).count == 1)
        #expect(try Self.violations("[1, 2, 3]", schema: bounded).count == 1)
        #expect(try Self.violations("[1, 2]", schema: bounded).isEmpty)
    }

    @Test func strictClosesEveryObjectAndOpenDoesNot() throws {
        let json = #"{"items": [{"name": "a", "extra": 1}], "more": "x"}"#
        #expect(try Self.violations(json, .strict).map(\.path).sorted() == ["$.items[0].extra", "$.more"])
        #expect(try Self.violations(json, .open).isEmpty)
    }

    @Test func nullIsRefusedEverywhere() throws {
        #expect(try Self.violations(#"{"items": [], "ratio": null}"#, .open).map(\.path) == ["$.ratio"])
        #expect(
            try Self.violations(#"{"items": [], "unknown": {"deep": null}}"#, .open).map(\.path) == ["$.unknown.deep"])
    }

    @Test func oneOfTakesExactlyOneBranch() throws {
        #expect(try Self.violations(#"{"items": [], "case": {"on": {}}}"#).isEmpty)
        #expect(try Self.violations(#"{"items": [], "case": {"maybe": {}}}"#).count == 1)
        // Open, both branches take an object with both keys.
        #expect(try Self.violations(#"{"items": [], "case": {"on": {}, "off": {}}}"#, .open).count == 1)
    }

    @Test func anyOfTakesOverlappingBranches() throws {
        #expect(try Self.violations(#"{"items": [], "either": {"name": "a"}}"#).isEmpty)
        #expect(try Self.violations(#"{"items": [], "either": {"job": "j", "name": "a"}}"#, .open).isEmpty)
        #expect(try !Self.violations(#"{"items": [], "either": {"job": "j", "name": "a"}}"#, .strict).isEmpty)
        #expect(try !Self.violations(#"{"items": [], "either": {"size": 1}}"#).isEmpty)
    }

    @Test func aReferenceToNothingFails() throws {
        #expect(
            try Self.violations("1", schema: .ref("Missing")).map(\.message) == [
                "$ref #/$defs/Missing names no definition"
            ])
    }

    @Test func depthIsBounded() throws {
        var schema = JSONSchema.array(.ref("Nested"))
        schema.definitions = ["Nested": .array(.ref("Nested"))]
        let deep = String(repeating: "[", count: 100) + String(repeating: "]", count: 100)
        #expect(try Self.violations(deep, schema: schema).contains { $0.message.hasPrefix("deeper than") })
    }
}
