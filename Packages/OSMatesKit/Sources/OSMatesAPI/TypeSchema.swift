import Foundation
import OSMatesDomain

// What differs between the surfaces' JSON: the error object each writes an explanation as (ADR-0169).
public struct SchemaContext {
    public var errorObject: any Decodable.Type

    public init(errorObject: any Decodable.Type) {
        self.errorObject = errorObject
    }
}

// Reads a type's schema by decoding it once with a probe decoder (ADR-0130 point 4).
public final class TypeSchema {
    public struct Failure: Error, Hashable, CustomStringConvertible {
        public var type: String
        public var codingPath: String
        public var reason: String

        public var description: String {
            "\(type) at \(codingPath.isEmpty ? "the root" : codingPath): \(reason)"
        }
    }

    public let context: SchemaContext
    public private(set) var definitions: [String: JSONSchema] = [:]
    private var names: [String: ObjectIdentifier] = [:]
    private var placeholders: [ObjectIdentifier: Any] = [:]
    private var inProgress: Set<ObjectIdentifier> = []

    public init(context: SchemaContext) {
        self.context = context
    }

    public static func document(for type: any Decodable.Type, context: SchemaContext) throws -> JSONSchema {
        let types = TypeSchema(context: context)
        return types.document(try types.schema(for: type))
    }

    public func document(_ root: JSONSchema) -> JSONSchema {
        resolved(root).reaching(definitions)
    }

    public func resolved(_ schema: JSONSchema) -> JSONSchema {
        schema.referencedName.flatMap { definitions[$0] } ?? schema
    }

    public func schema(for type: any Decodable.Type) throws -> JSONSchema {
        try schema(for: type, at: [])
    }

    func schema(for type: any Decodable.Type, at path: [String]) throws -> JSONSchema {
        if let (schema, _) = Self.scalar(type) {
            return schema
        }
        if type == Duration.self {
            throw failure(type, path, "Duration encodes as [high, low] attoseconds; store Milliseconds")
        }
        if type is any ProbedOptional.Type {
            throw failure(type, path, "an optional outside a property encodes null; leave the value out instead")
        }
        if let sequence = type as? any ProbedSequence.Type {
            return .array(try schema(for: sequence.elementType, at: path + ["[]"]), unique: sequence.unique)
        }
        if let map = type as? any ProbedMap.Type {
            return .map(try schema(for: map.valueType, at: path + ["{}"]), keys: try keys(map.keyType, type, path))
        }
        return .ref(try define(type, at: path))
    }

    func placeholder(of type: any Decodable.Type, at path: [String]) throws -> Any {
        if let (_, value) = Self.scalar(type) {
            return value
        }
        if let optional = type as? any ProbedOptional.Type {
            return optional.nothing
        }
        if let collection = type as? any ProbedCollection.Type {
            return collection.empty
        }
        _ = try schema(for: type, at: path)
        guard let value = placeholders[ObjectIdentifier(type)] else {
            throw failure(type, path, "it needs a value of itself to be decoded; make the property optional")
        }
        return value
    }

    private func define(_ type: any Decodable.Type, at path: [String]) throws -> String {
        let id = ObjectIdentifier(type)
        let name = try name(of: type, at: path)
        if definitions[name] != nil || inProgress.contains(id) {
            return name
        }
        inProgress.insert(id)
        defer { inProgress.remove(id) }
        let (schema, value): (JSONSchema, Any)
        if let described = type as? any SchemaDescribed.Type {
            (schema, value) = (try described.schema(in: self), described.schemaPlaceholder)
        } else if let cases = type as? any (EncodedCases & Decodable).Type {
            (schema, value) = try walk(cases, at: path)
        } else if let iterable = type as? any (CaseIterable & Encodable & Decodable).Type {
            (schema, value) = try enumeration(iterable, at: path)
        } else {
            (schema, value) = try probe(type, presenting: [], at: path)
        }
        definitions[name] = schema
        placeholders[id] = value
        return name
    }

    // Without modules, a generic's arguments joined by `-`, which a URI fragment takes.
    private func name(of type: Any.Type, at path: [String]) throws -> String {
        let full = String(reflecting: type)
        guard !full.contains("(") else {
            throw failure(type, path, "it has no stable name; declare it at file scope or nested, internal or public")
        }
        let name = full.split(whereSeparator: { "<>, ".contains($0) }).map {
            $0.split(separator: ".").dropFirst().joined(separator: ".")
        }.joined(separator: "-")
        let id = ObjectIdentifier(type)
        if let other = names[name], other != id {
            throw failure(type, path, "another type has the name \(name)")
        }
        names[name] = id
        return name
    }

    private func keys(_ key: Any.Type, _ map: Any.Type, _ path: [String]) throws -> JSONSchema? {
        if key == String.self || key == Int.self {
            return nil
        }
        if let named = key as? any (CodingKeyRepresentable & CaseIterable).Type {
            return .enumeration(Self.codingKeys(of: named))
        }
        if key is any CodingKeyRepresentable.Type {
            return nil
        }
        throw failure(
            map, path, "a dictionary keyed by \(key) encodes as an array; make the key CodingKeyRepresentable")
    }

    private static func codingKeys<Key: CodingKeyRepresentable & CaseIterable>(of _: Key.Type) -> [String] {
        Key.allCases.map(\.codingKey.stringValue)
    }

    func probe(_ type: any Decodable.Type, presenting keys: [String], at path: [String]) throws -> (JSONSchema, Any) {
        let probe = Probe(types: self, type: type, path: path, presented: keys)
        let value: Any
        do {
            value = try type.init(from: probe)
        } catch let failure as Failure {
            throw failure
        } catch {
            throw failure(
                type, path,
                "its init(from:) throws on the probe's placeholders (\(error)); a raw enum needs CaseIterable, an enum "
                    + "with associated values EncodedCases, a type with hand-written Codable SchemaDescribed")
        }
        guard let schema = probe.recorded?.schema else {
            throw failure(type, path, "its init(from:) decodes nothing; describe it with SchemaDescribed")
        }
        return (schema, value)
    }

    // A case without values is its name; each other case is its name as the only key, decoded by the type's own
    // init(from:).
    private func walk(_ type: any (EncodedCases & Decodable).Type, at path: [String]) throws -> (JSONSchema, Any) {
        var branches: [JSONSchema] = []
        var first: Any?
        for name in Self.caseNames(of: type) {
            if let value = Self.named(type, name) {
                branches.append(.enumeration([name]))
                first = first ?? value
                continue
            }
            let (schema, value) = try probe(type, presenting: [name], at: path + ["<\(name)>"])
            guard let decoded = value as? any EncodedCases, Self.caseName(of: decoded) == name,
                schema.properties?.keys.sorted() == [name]
            else {
                throw failure(type, path, "the listed case \(name) does not decode as that case")
            }
            branches.append(schema)
            first = first ?? value
        }
        guard let first else {
            throw failure(type, path, "it lists no case")
        }
        return (.oneOf(branches), first)
    }

    // The case a string decodes as, when its name alone is the case.
    private static func named(_ type: any (EncodedCases & Decodable).Type, _ name: String) -> (any EncodedCases)? {
        guard let data = try? JSONEncoder().encode(name),
            let value = (try? JSONDecoder().decode(type, from: data)) as? any EncodedCases, caseName(of: value) == name
        else { return nil }
        return value
    }

    private static func caseNames<Cases: EncodedCases>(of _: Cases.Type) -> [String] {
        Cases.EncodedCase.allCases.map(\.rawValue)
    }

    private static func caseName<Cases: EncodedCases>(of value: Cases) -> String {
        value.encodedCase.rawValue
    }

    private func enumeration(_ type: any (CaseIterable & Encodable & Decodable).Type, at path: [String]) throws
        -> (JSONSchema, Any)
    {
        let cases = Self.allCases(of: type)
        let decoder = JSONDecoder()
        let values = try cases.map { value -> JSONSchema.Value in
            guard let data = try? JSONEncoder().encode(value),
                let decoded = try? decoder.decode(JSONSchema.Value.self, from: data)
            else {
                throw failure(type, path, "a case encodes as no string or integer; conform it to EncodedCases")
            }
            return decoded
        }
        guard let first = cases.first else {
            throw failure(type, path, "it has no case")
        }
        var schema = JSONSchema()
        if values.allSatisfy({ if case .string = $0 { true } else { false } }) {
            schema.type = .string
        } else if values.allSatisfy({ if case .integer = $0 { true } else { false } }) {
            schema.type = .integer
        }
        schema.values = values
        return (schema, first)
    }

    private static func allCases<Cases: CaseIterable & Encodable>(of _: Cases.Type) -> [any Encodable] {
        Cases.allCases.map { $0 }
    }

    func failure(_ type: Any.Type, _ path: [String], _ reason: String) -> Failure {
        Failure(
            type: String(reflecting: type), codingPath: path.joined(separator: ".").replacing(".[]", with: "[]"),
            reason: reason)
    }

    static func scalar(_ type: Any.Type) -> (JSONSchema, Any)? {
        let id = ObjectIdentifier(type)
        let integers: [(Any.Type, Any)] = [
            (Int.self, Int(0)), (Int8.self, Int8(0)), (Int16.self, Int16(0)), (Int32.self, Int32(0)),
            (Int64.self, Int64(0)),
        ]
        let unsigned: [(Any.Type, Any)] = [
            (UInt.self, UInt(0)), (UInt8.self, UInt8(0)), (UInt16.self, UInt16(0)), (UInt32.self, UInt32(0)),
            (UInt64.self, UInt64(0)),
        ]
        if let (_, zero) = integers.first(where: { ObjectIdentifier($0.0) == id }) {
            return (JSONSchema.integer, zero)
        }
        if let (_, zero) = unsigned.first(where: { ObjectIdentifier($0.0) == id }) {
            return (JSONSchema.unsigned, zero)
        }
        switch id {
        case ObjectIdentifier(String.self): return (JSONSchema.string, "")
        case ObjectIdentifier(Bool.self): return (JSONSchema.boolean, false)
        case ObjectIdentifier(Double.self): return (JSONSchema.number, Double(0))
        case ObjectIdentifier(Float.self): return (JSONSchema.number, Float(0))
        case ObjectIdentifier(Decimal.self): return (JSONSchema.number, Decimal(0))
        case ObjectIdentifier(Date.self):
            return (JSONSchema.string(format: "date-time"), Date(timeIntervalSince1970: 0))
        case ObjectIdentifier(URL.self): return (JSONSchema.string(format: "uri"), URL(filePath: "/"))
        case ObjectIdentifier(UUID.self):
            return (JSONSchema.string(format: "uuid"), UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)))
        case ObjectIdentifier(Data.self):
            var schema = JSONSchema.string
            schema.contentEncoding = "base64"
            return (schema, Data())
        default: return nil
        }
    }
}

// Collections and optionals are known before anything decodes.
protocol ProbedOptional {
    static var wrappedType: any Decodable.Type { get }
    static var nothing: Any { get }
}

extension Optional: ProbedOptional where Wrapped: Decodable {
    static var wrappedType: any Decodable.Type { Wrapped.self }
    static var nothing: Any { Wrapped?.none as Any }
}

protocol ProbedCollection {
    static var empty: Any { get }
}

protocol ProbedSequence: ProbedCollection {
    static var elementType: any Decodable.Type { get }
    static var unique: Bool { get }
}

extension Array: ProbedCollection, ProbedSequence where Element: Decodable {
    static var empty: Any { [Element]() }
    static var elementType: any Decodable.Type { Element.self }
    static var unique: Bool { false }
}

extension Set: ProbedCollection, ProbedSequence where Element: Decodable {
    static var empty: Any { Set<Element>() }
    static var elementType: any Decodable.Type { Element.self }
    static var unique: Bool { true }
}

protocol ProbedMap: ProbedCollection {
    static var keyType: Any.Type { get }
    static var valueType: any Decodable.Type { get }
}

extension Dictionary: ProbedCollection, ProbedMap where Key: Decodable, Value: Decodable {
    static var empty: Any { [Key: Value]() }
    static var keyType: Any.Type { Key.self }
    static var valueType: any Decodable.Type { Value.self }
}

final class Recorded {
    var properties: [String: JSONSchema] = [:]
    var nested: [String: Recorded] = [:]
    var required: Set<String> = []
    var single: JSONSchema?
    var isObject = false

    var schema: JSONSchema? {
        if let single { return single }
        guard isObject else { return nil }
        var all = properties
        for (key, record) in nested {
            all[key] = record.schema ?? .object()
        }
        return .object(all, required: Array(required))
    }
}

final class Probe: Decoder {
    let types: TypeSchema
    let type: Any.Type
    let path: [String]
    let presented: [String]
    var recorded: Recorded?

    init(types: TypeSchema, type: Any.Type, path: [String], presented: [String]) {
        self.types = types
        self.type = type
        self.path = path
        self.presented = presented
    }

    var codingPath: [any CodingKey] { [] }
    var userInfo: [CodingUserInfoKey: Any] { [:] }

    func container<Key: CodingKey>(keyedBy type: Key.Type) throws -> KeyedDecodingContainer<Key> {
        let record = recorded ?? Recorded()
        record.isObject = true
        recorded = record
        return KeyedDecodingContainer(
            KeyedProbe<Key>(types: types, type: type, path: path, record: record, presented: presented))
    }

    func unkeyedContainer() throws -> any UnkeyedDecodingContainer {
        throw types.failure(type, path, "an unkeyed container that is no collection; describe it with SchemaDescribed")
    }

    func singleValueContainer() throws -> any SingleValueDecodingContainer {
        let record = recorded ?? Recorded()
        recorded = record
        return SingleProbe(types: types, type: type, path: path, record: record)
    }
}

struct KeyedProbe<Key: CodingKey>: KeyedDecodingContainerProtocol {
    let types: TypeSchema
    let type: Any.Type
    let path: [String]
    let record: Recorded
    let presented: [String]

    var codingPath: [any CodingKey] { [] }
    var allKeys: [Key] { presented.compactMap(Key.init(stringValue:)) }

    func contains(_ key: Key) -> Bool {
        presented.contains(key.stringValue)
    }

    func decodeNil(forKey key: Key) throws -> Bool {
        false
    }

    private func required<T: Decodable>(_ type: T.Type, _ key: Key) throws -> T {
        let here = path + [key.stringValue]
        record.properties[key.stringValue] = try types.schema(for: type, at: here)
        record.required.insert(key.stringValue)
        guard let value = try types.placeholder(of: type, at: here) as? T else {
            throw types.failure(type, here, "no placeholder of this type")
        }
        return value
    }

    private func optional<T: Decodable>(_ type: T.Type, _ key: Key) throws -> T? {
        record.properties[key.stringValue] = try types.schema(for: type, at: path + [key.stringValue])
        return nil
    }

    func decode<T: Decodable>(_ type: T.Type, forKey key: Key) throws -> T { try required(type, key) }
    func decode(_ type: Bool.Type, forKey key: Key) throws -> Bool { try required(type, key) }
    func decode(_ type: String.Type, forKey key: Key) throws -> String { try required(type, key) }
    func decode(_ type: Double.Type, forKey key: Key) throws -> Double { try required(type, key) }
    func decode(_ type: Float.Type, forKey key: Key) throws -> Float { try required(type, key) }
    func decode(_ type: Int.Type, forKey key: Key) throws -> Int { try required(type, key) }
    func decode(_ type: Int8.Type, forKey key: Key) throws -> Int8 { try required(type, key) }
    func decode(_ type: Int16.Type, forKey key: Key) throws -> Int16 { try required(type, key) }
    func decode(_ type: Int32.Type, forKey key: Key) throws -> Int32 { try required(type, key) }
    func decode(_ type: Int64.Type, forKey key: Key) throws -> Int64 { try required(type, key) }
    func decode(_ type: UInt.Type, forKey key: Key) throws -> UInt { try required(type, key) }
    func decode(_ type: UInt8.Type, forKey key: Key) throws -> UInt8 { try required(type, key) }
    func decode(_ type: UInt16.Type, forKey key: Key) throws -> UInt16 { try required(type, key) }
    func decode(_ type: UInt32.Type, forKey key: Key) throws -> UInt32 { try required(type, key) }
    func decode(_ type: UInt64.Type, forKey key: Key) throws -> UInt64 { try required(type, key) }

    func decodeIfPresent<T: Decodable>(_ type: T.Type, forKey key: Key) throws -> T? { try optional(type, key) }
    func decodeIfPresent(_ type: Bool.Type, forKey key: Key) throws -> Bool? { try optional(type, key) }
    func decodeIfPresent(_ type: String.Type, forKey key: Key) throws -> String? { try optional(type, key) }
    func decodeIfPresent(_ type: Double.Type, forKey key: Key) throws -> Double? { try optional(type, key) }
    func decodeIfPresent(_ type: Float.Type, forKey key: Key) throws -> Float? { try optional(type, key) }
    func decodeIfPresent(_ type: Int.Type, forKey key: Key) throws -> Int? { try optional(type, key) }
    func decodeIfPresent(_ type: Int8.Type, forKey key: Key) throws -> Int8? { try optional(type, key) }
    func decodeIfPresent(_ type: Int16.Type, forKey key: Key) throws -> Int16? { try optional(type, key) }
    func decodeIfPresent(_ type: Int32.Type, forKey key: Key) throws -> Int32? { try optional(type, key) }
    func decodeIfPresent(_ type: Int64.Type, forKey key: Key) throws -> Int64? { try optional(type, key) }
    func decodeIfPresent(_ type: UInt.Type, forKey key: Key) throws -> UInt? { try optional(type, key) }
    func decodeIfPresent(_ type: UInt8.Type, forKey key: Key) throws -> UInt8? { try optional(type, key) }
    func decodeIfPresent(_ type: UInt16.Type, forKey key: Key) throws -> UInt16? { try optional(type, key) }
    func decodeIfPresent(_ type: UInt32.Type, forKey key: Key) throws -> UInt32? { try optional(type, key) }
    func decodeIfPresent(_ type: UInt64.Type, forKey key: Key) throws -> UInt64? { try optional(type, key) }

    func nestedContainer<NestedKey: CodingKey>(keyedBy keys: NestedKey.Type, forKey key: Key) throws
        -> KeyedDecodingContainer<NestedKey>
    {
        let nested = record.nested[key.stringValue] ?? Recorded()
        nested.isObject = true
        record.nested[key.stringValue] = nested
        record.required.insert(key.stringValue)
        return KeyedDecodingContainer(
            KeyedProbe<NestedKey>(
                types: types, type: type, path: path + [key.stringValue], record: nested, presented: []))
    }

    func nestedUnkeyedContainer(forKey key: Key) throws -> any UnkeyedDecodingContainer {
        throw types.failure(
            type, path + [key.stringValue],
            "an unkeyed container that is no collection; describe it with SchemaDescribed")
    }

    func superDecoder() throws -> any Decoder {
        throw types.failure(type, path, "a super decoder; describe the type with SchemaDescribed")
    }

    func superDecoder(forKey key: Key) throws -> any Decoder {
        throw types.failure(type, path + [key.stringValue], "a super decoder; describe the type with SchemaDescribed")
    }
}

struct SingleProbe: SingleValueDecodingContainer {
    let types: TypeSchema
    let type: Any.Type
    let path: [String]
    let record: Recorded

    var codingPath: [any CodingKey] { [] }

    func decodeNil() -> Bool {
        false
    }

    func decode<T: Decodable>(_ type: T.Type) throws -> T {
        record.single = try types.schema(for: type, at: path)
        guard let value = try types.placeholder(of: type, at: path) as? T else {
            throw types.failure(type, path, "no placeholder of this type")
        }
        return value
    }

    func decode(_ type: Bool.Type) throws -> Bool { try scalar(type) }
    func decode(_ type: String.Type) throws -> String { try scalar(type) }
    func decode(_ type: Double.Type) throws -> Double { try scalar(type) }
    func decode(_ type: Float.Type) throws -> Float { try scalar(type) }
    func decode(_ type: Int.Type) throws -> Int { try scalar(type) }
    func decode(_ type: Int8.Type) throws -> Int8 { try scalar(type) }
    func decode(_ type: Int16.Type) throws -> Int16 { try scalar(type) }
    func decode(_ type: Int32.Type) throws -> Int32 { try scalar(type) }
    func decode(_ type: Int64.Type) throws -> Int64 { try scalar(type) }
    func decode(_ type: UInt.Type) throws -> UInt { try scalar(type) }
    func decode(_ type: UInt8.Type) throws -> UInt8 { try scalar(type) }
    func decode(_ type: UInt16.Type) throws -> UInt16 { try scalar(type) }
    func decode(_ type: UInt32.Type) throws -> UInt32 { try scalar(type) }
    func decode(_ type: UInt64.Type) throws -> UInt64 { try scalar(type) }

    private func scalar<T: Decodable>(_ type: T.Type) throws -> T {
        guard let (schema, value) = TypeSchema.scalar(type), let value = value as? T else {
            throw types.failure(type, path, "no placeholder of this type")
        }
        record.single = schema
        return value
    }
}
