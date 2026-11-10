import Foundation
import OSMatesAPI
import OSMatesDomain
import Testing

struct Probed: Codable {
    struct Inner: Codable {
        var count: UInt64
    }

    var name: String
    var note: String?
    var inner: Inner
    var job: JobID
    var tags: Set<String>
    var sizes: [String: Int]
    var streams: [Stream: UInt64]
    var kind: Flavor
    var when: Date
    var bytes: Data
    var link: URL
    var id: UUID
    var elapsed: Milliseconds
}

enum Stream: String, Codable, CaseIterable, CodingKeyRepresentable {
    case stdout, stderr
}

enum Flavor: String, Codable, CaseIterable {
    case sweet, sour
}

// A tree, as an accessibility tree's elements are.
struct Node: Codable {
    var label: String
    var children: [Node]
}

enum Outcome: Codable, Hashable, EncodedCases {
    case done
    case moved(to: String, by: Int?)
    case failed(String)

    enum EncodedCase: String, CaseIterable, Hashable, Sendable {
        case done, moved, failed
    }

    var encodedCase: EncodedCase {
        switch self {
        case .done: .done
        case .moved: .moved
        case .failed: .failed
        }
    }

    init(from decoder: any Decoder) throws {
        let coded = try CaseDecoder<EncodedCase>(decoder)
        switch coded.name {
        case .done: self = .done
        case .moved: self = .moved(to: try coded.value("to"), by: try coded.optional("by"))
        case .failed: self = .failed(try coded.value("reason"))
        }
    }

    func encode(to encoder: any Encoder) throws {
        switch self {
        case .done: try CaseEncoder.name(encodedCase, to: encoder)
        case .moved(let to, let by):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(to, "to")
            try values.encodeIfPresent(by, "by")
        case .failed(let reason):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(reason, "reason")
        }
    }
}

// Swift's synthesized form: `{}` for a case without values, `_0` for a value without a label.
enum Synthesized: Codable, EncodedCases {
    case done
    case failed(String)

    enum EncodedCase: String, CaseIterable, Hashable, Sendable {
        case done, failed
    }

    var encodedCase: EncodedCase {
        switch self {
        case .done: .done
        case .failed: .failed
        }
    }
}

struct Failed: Codable {
    var failure: Explanation
}

enum Unlisted: String, Codable {
    case a, b
}

struct HoldsUnlisted: Codable {
    var value: Unlisted
}

struct HoldsDuration: Codable {
    var wait: Duration
}

struct Strict: Codable {
    var text: String

    init(from decoder: any Decoder) throws {
        text = try decoder.singleValueContainer().decode(String.self)
        guard !text.isEmpty else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "empty"))
        }
    }
}

enum Misnamed: Codable, EncodedCases {
    case one(Int)

    enum EncodedCase: String, CaseIterable, Hashable, Sendable {
        case one, two
    }

    var encodedCase: EncodedCase { .one }
}

enum Mislabelled: Codable, EncodedCases {
    case one(Int)
    case two(Int)

    enum EncodedCase: String, CaseIterable, Hashable, Sendable {
        case one, two
    }

    var encodedCase: EncodedCase { .one }
}

private struct Hidden: Codable {
    var text: String
}

struct HoldsHidden: Codable {
    fileprivate var hidden: Hidden
}

struct Pair: Codable {
    var first: Int
    var second: Int

    init(from decoder: any Decoder) throws {
        var list = try decoder.unkeyedContainer()
        first = try list.decode(Int.self)
        second = try list.decode(Int.self)
    }

    func encode(to encoder: any Encoder) throws {
        var list = encoder.unkeyedContainer()
        try list.encode(first)
        try list.encode(second)
    }
}

struct Words: Codable {
    var text: HostText
}

struct Point: Codable, Hashable {
    var x: Int
}

struct KeyedByPoint: Codable {
    var map: [Point: Int]
}

struct HoldsOptionals: Codable {
    var list: [String?]
}

struct DecodesNothing: Codable {
    init(from decoder: any Decoder) throws {}

    func encode(to encoder: any Encoder) throws {}
}

final class Chain: Codable {
    let label: String
    let next: Chain
}

// The probe decoder reads the schema from the type's own Codable (ADR-0130 point 4).
@Suite struct TypeSchemaTests {
    static func document(_ type: any Decodable.Type, _ context: SchemaContext = .commandLine) throws -> JSONSchema {
        try TypeSchema.document(for: type, context: context)
    }

    static func refusal(_ type: any Decodable.Type) -> TypeSchema.Failure? {
        do {
            _ = try document(type)
            return nil
        } catch {
            return error as? TypeSchema.Failure
        }
    }

    @Test func aStructsPropertiesAreRequiredUnlessOptional() throws {
        let schema = try Self.document(Probed.self)
        #expect(schema.type == .object)
        #expect(schema.required?.contains("name") == true)
        #expect(schema.required?.contains("note") == false)
        #expect(schema.properties?["note"] == .string)
        #expect(Set(schema.properties?.keys.map { $0 } ?? []).count == 13)
    }

    @Test func nestedTypesAreDefinitionsByTheirNames() throws {
        let schema = try Self.document(Probed.self)
        #expect(schema.properties?["inner"] == .ref("Probed.Inner"))
        #expect(schema.definitions?["Probed.Inner"]?.properties?["count"] == .unsigned)
        #expect(schema.properties?["kind"] == .ref("Flavor"))
        #expect(schema.definitions?["Flavor"] == .enumeration(["sweet", "sour"]))
    }

    @Test func aTypeMetAgainIsAReference() throws {
        let schema = try Self.document(Node.self)
        #expect(schema.properties?["children"] == .array(.ref("Node")))
        #expect(schema.definitions?["Node"]?.properties?["label"] == .string)
    }

    @Test func collectionsAndKeys() throws {
        let schema = try Self.document(Probed.self)
        #expect(schema.properties?["tags"] == .array(.string, unique: true))
        #expect(schema.properties?["sizes"] == .map(.integer))
        #expect(schema.properties?["streams"] == .map(.unsigned, keys: .enumeration(["stdout", "stderr"])))
    }

    @Test func scalarsHaveTheirFormats() throws {
        let schema = try Self.document(Probed.self)
        #expect(schema.properties?["when"] == .string(format: "date-time"))
        #expect(schema.properties?["bytes"]?.contentEncoding == "base64")
        #expect(schema.properties?["link"] == .string(format: "uri"))
        #expect(schema.properties?["id"] == .string(format: "uuid"))
        #expect(schema.definitions?["Milliseconds"] == .integer)
    }

    // JobID throws on the probe's empty string; its placeholder lets Probed decode to its end.
    @Test func aDescribedTypeStandsInThroughItsPlaceholder() throws {
        let schema = try Self.document(Probed.self)
        #expect(schema.properties?["job"] == .ref("JobID"))
        #expect(schema.definitions?["JobID"] == .string)
    }

    // A case without values is its name; a case with values is its name as the one key, its values under labels.
    @Test func anEnumWithValuesIsOneOfItsCases() throws {
        let schema = try Self.document(Outcome.self)
        let branches = try #require(schema.oneOf)
        #expect(branches.count == 3)
        #expect(branches[0] == .enumeration(["done"]))
        #expect(
            branches[1]
                == .object(
                    ["moved": .object(["to": .string, "by": .integer], required: ["to"])], required: ["moved"]))
        #expect(
            branches[2] == .object(["failed": .object(["reason": .string], required: ["reason"])], required: ["failed"])
        )
        for value in [Outcome.done, .moved(to: "b", by: nil), .moved(to: "b", by: 2), .failed("x")] {
            let json = try JSONEncoder().encode(value)
            #expect(try JSONDecoder().decode(Outcome.self, from: json) == value)
            let list = try PropertyListEncoder().encode([value])
            #expect(try PropertyListDecoder().decode([Outcome].self, from: list) == [value])
        }
        #expect(String(decoding: try JSONEncoder().encode(Outcome.done), as: UTF8.self) == #""done""#)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(Outcome.self, from: Data(#""failed""#.utf8)) }
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(Outcome.self, from: Data(#""left""#.utf8)) }
    }

    @Test func swiftsOwnFormShowsItsEmptyObjectAndPositionalKey() throws {
        let branches = try #require(try Self.document(Synthesized.self).oneOf)
        #expect(branches[0] == .object(["done": .object()], required: ["done"]))
        #expect(branches[1] == .object(["failed": .object(["_0": .string], required: ["_0"])], required: ["failed"]))
    }

    @Test func hostTextIsOneString() throws {
        #expect(try Self.document(Words.self).definitions?["HostText"] == .string)
    }

    @Test func anExplanationIsItsSurfacesErrorObject() throws {
        let schema = try Self.document(Failed.self)
        #expect(schema.properties?["failure"] == .ref("Explanation"))
        #expect(schema.definitions?["Explanation"] == .ref("CommandLineError.Body"))
        #expect(schema.definitions?["CommandLineError.Body"]?.required == ["actions", "kind", "message"])
    }

    @Test func refusalsNameTheTypeAndThePath() throws {
        let unlisted = try #require(Self.refusal(HoldsUnlisted.self))
        #expect(unlisted.type.hasSuffix("Unlisted") && unlisted.codingPath == "value")
        #expect(unlisted.reason.contains("CaseIterable"))

        let duration = try #require(Self.refusal(HoldsDuration.self))
        #expect(duration.codingPath == "wait" && duration.reason.contains("Milliseconds"))

        let strict = try #require(Self.refusal(Strict.self))
        #expect(strict.type.hasSuffix("Strict") && strict.reason.contains("SchemaDescribed"))

        let misnamed = try #require(Self.refusal(Misnamed.self))
        #expect(misnamed.codingPath == "<two>")

        let mislabelled = try #require(Self.refusal(Mislabelled.self))
        #expect(mislabelled.reason.contains("two"))

        let hidden = try #require(Self.refusal(HoldsHidden.self))
        #expect(hidden.codingPath == "hidden" && hidden.reason.contains("stable name"))

        let pair = try #require(Self.refusal(Pair.self))
        #expect(pair.reason.contains("unkeyed"))

        let keyed = try #require(Self.refusal(KeyedByPoint.self))
        #expect(keyed.codingPath == "map" && keyed.reason.contains("CodingKeyRepresentable"))

        let optionals = try #require(Self.refusal(HoldsOptionals.self))
        #expect(optionals.codingPath == "list[]" && optionals.reason.contains("optional outside a property"))

        let nothing = try #require(Self.refusal(DecodesNothing.self))
        #expect(nothing.codingPath.isEmpty && nothing.reason.contains("decodes nothing"))

        let chain = try #require(Self.refusal(Chain.self))
        #expect(chain.codingPath == "next" && chain.reason.contains("a value of itself"))
    }
}
