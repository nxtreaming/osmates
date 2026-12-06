import Foundation

// The JSON Schema 2020-12 keywords OSMates writes (ADR-0130 point 3).
public struct JSONSchema: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Hashable, Sendable, CaseIterable {
        case object, array, string, integer, number, boolean
    }

    // A value of `enum`.
    public enum Value: Codable, Hashable, Sendable, Comparable {
        case string(String)
        case integer(Int64)

        public init(from decoder: any Decoder) throws {
            let single = try decoder.singleValueContainer()
            if let integer = try? single.decode(Int64.self) {
                self = .integer(integer)
            } else {
                self = .string(try single.decode(String.self))
            }
        }

        public func encode(to encoder: any Encoder) throws {
            var single = encoder.singleValueContainer()
            switch self {
            case .string(let text): try single.encode(text)
            case .integer(let number): try single.encode(number)
            }
        }
    }

    public var dialect: String?
    public var id: String?
    public var ref: String?
    public var definitions: [String: JSONSchema]?
    public var type: Kind?
    public var properties: [String: JSONSchema]?
    public var required: [String]?
    public var items: JSONSchema? {
        get { boxedItems?.value }
        set { boxedItems = newValue.map(Box.init) }
    }
    public var additionalProperties: JSONSchema? {
        get { boxedAdditionalProperties?.value }
        set { boxedAdditionalProperties = newValue.map(Box.init) }
    }
    public var propertyNames: JSONSchema? {
        get { boxedPropertyNames?.value }
        set { boxedPropertyNames = newValue.map(Box.init) }
    }
    public var values: [Value]?
    public var oneOf: [JSONSchema]?
    public var anyOf: [JSONSchema]?
    public var format: String?
    // An ECMA-262 pattern, which JSON Schema doesn't anchor.
    public var pattern: String?
    public var maxLength: Int?
    public var contentEncoding: String?
    public var minimum: Int64?
    public var maximum: Int64?
    public var multipleOf: Int64?
    public var minItems: Int?
    public var maxItems: Int?
    public var uniqueItems: Bool?
    // A branch's stable name, which api-baseline keys it by in place of its position (ADR-0130 point 12).
    public var title: String?
    public var description: String?
    public var deprecated: Bool?

    private var boxedItems: Box?
    private var boxedAdditionalProperties: Box?
    private var boxedPropertyNames: Box?

    private enum CodingKeys: String, CodingKey {
        case dialect = "$schema"
        case id = "$id"
        case ref = "$ref"
        case definitions = "$defs"
        case values = "enum"
        case boxedItems = "items"
        case boxedAdditionalProperties = "additionalProperties"
        case boxedPropertyNames = "propertyNames"
        case type, properties, required, oneOf, anyOf, format, pattern, maxLength, contentEncoding, minimum, maximum
        case multipleOf, minItems, maxItems
        case uniqueItems, title, description, deprecated
    }

    private final class Box: Codable, Hashable, Sendable {
        let value: JSONSchema

        init(_ value: JSONSchema) {
            self.value = value
        }

        init(from decoder: any Decoder) throws {
            value = try JSONSchema(from: decoder)
        }

        func encode(to encoder: any Encoder) throws {
            try value.encode(to: encoder)
        }

        static func == (lhs: Box, rhs: Box) -> Bool {
            lhs.value == rhs.value
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(value)
        }
    }

    public init(type: Kind? = nil) {
        self.type = type
    }
}

extension JSONSchema {
    public static let string = JSONSchema(type: .string)
    public static let integer = JSONSchema(type: .integer)
    public static let number = JSONSchema(type: .number)
    public static let boolean = JSONSchema(type: .boolean)

    public static var unsigned: JSONSchema {
        var schema = JSONSchema.integer
        schema.minimum = 0
        return schema
    }

    public static func string(format: String) -> JSONSchema {
        var schema = JSONSchema.string
        schema.format = format
        return schema
    }

    public static func string(pattern: String, maxLength: Int? = nil) -> JSONSchema {
        var schema = JSONSchema.string
        schema.pattern = pattern
        schema.maxLength = maxLength
        return schema
    }

    public static func enumeration(_ values: [String]) -> JSONSchema {
        var schema = JSONSchema.string
        schema.values = values.map(Value.string)
        return schema
    }

    public static func object(_ properties: [String: JSONSchema] = [:], required: [String] = []) -> JSONSchema {
        var schema = JSONSchema(type: .object)
        schema.properties = properties.isEmpty ? nil : properties
        schema.required = required.isEmpty ? nil : required.sorted()
        return schema
    }

    public static func map(_ values: JSONSchema, keys: JSONSchema? = nil) -> JSONSchema {
        var schema = JSONSchema(type: .object)
        schema.additionalProperties = values
        schema.propertyNames = keys
        return schema
    }

    public static func array(_ items: JSONSchema, unique: Bool = false) -> JSONSchema {
        var schema = JSONSchema(type: .array)
        schema.items = items
        schema.uniqueItems = unique ? true : nil
        return schema
    }

    public static func ref(_ name: String) -> JSONSchema {
        var schema = JSONSchema()
        schema.ref = "#/$defs/\(name)"
        return schema
    }

    public static func oneOf(_ branches: [JSONSchema]) -> JSONSchema {
        var schema = JSONSchema()
        schema.oneOf = branches
        return schema
    }

    // Branches that may overlap, as an open handle and a result do (ADR-0130 point 7).
    public static func anyOf(_ branches: [JSONSchema]) -> JSONSchema {
        var schema = JSONSchema()
        schema.anyOf = branches
        return schema
    }

    public var referencedName: String? {
        ref.flatMap { $0.hasPrefix("#/$defs/") ? String($0.dropFirst("#/$defs/".count)) : nil }
    }

    public func adding(_ name: String, _ schema: JSONSchema, required isRequired: Bool) -> JSONSchema {
        var copy = self
        copy.properties = (properties ?? [:]).merging([name: schema]) { _, new in new }
        if isRequired {
            copy.required = Array(Set(required ?? []).union([name])).sorted()
        }
        return copy
    }

    public func rewritten(_ body: (JSONSchema) -> JSONSchema) -> JSONSchema {
        var copy = body(self)
        copy.definitions = copy.definitions?.mapValues { $0.rewritten(body) }
        copy.properties = copy.properties?.mapValues { $0.rewritten(body) }
        copy.items = copy.items?.rewritten(body)
        copy.additionalProperties = copy.additionalProperties?.rewritten(body)
        copy.propertyNames = copy.propertyNames?.rewritten(body)
        copy.oneOf = copy.oneOf?.map { $0.rewritten(body) }
        copy.anyOf = copy.anyOf?.map { $0.rewritten(body) }
        return copy
    }

    public var references: Set<String> {
        var found = Set(referencedName.map { [$0] } ?? [])
        for child in children {
            found.formUnion(child.references)
        }
        return found
    }

    var children: [JSONSchema] {
        Array((properties ?? [:]).values) + [items, additionalProperties, propertyNames].compactMap { $0 }
            + (oneOf ?? []) + (anyOf ?? [])
    }

    public func reaching(_ pool: [String: JSONSchema]) -> JSONSchema {
        var copy = self
        let pool = pool.merging(definitions ?? [:]) { _, own in own }
        var reached: [String: JSONSchema] = [:]
        var pending = Array(references)
        while let name = pending.popLast() {
            guard reached[name] == nil, let definition = pool[name] else { continue }
            reached[name] = definition
            pending += definition.references
        }
        copy.definitions = reached.isEmpty ? nil : reached
        return copy
    }
}
