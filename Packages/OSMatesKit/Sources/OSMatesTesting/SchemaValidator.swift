import Foundation
import OSMatesAPI

// Null is refused everywhere, `strict` closes every object, and `format` is an annotation only (ADR-0130). A pattern is
// searched for, unanchored, as JSON Schema says.
public struct SchemaValidator {
    public enum Mode: Sendable {
        case open, strict
    }

    public struct Violation: Hashable, Sendable, CustomStringConvertible {
        public var path: String
        public var message: String

        public var description: String {
            "\(path): \(message)"
        }
    }

    public static let maximumDepth = 64

    let root: [String: Any]

    public init(_ schema: JSONSchema) throws {
        let data = try JSONEncoder().encode(schema)
        root = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
    }

    public init(file: URL) throws {
        root = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any] ?? [:]
    }

    public func violations(of data: Data, mode: Mode) throws -> [Violation] {
        violations(of: try JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed), mode: mode)
    }

    public func violations(of instance: Any, mode: Mode) -> [Violation] {
        check(instance, against: root, at: "$", mode: mode, depth: 0)
    }

    private var definitions: [String: Any] {
        root["$defs"] as? [String: Any] ?? [:]
    }

    private func check(_ instance: Any, against schema: [String: Any], at path: String, mode: Mode, depth: Int)
        -> [Violation]
    {
        guard depth < Self.maximumDepth else {
            return [Violation(path: path, message: "deeper than \(Self.maximumDepth)")]
        }
        if instance is NSNull {
            return [Violation(path: path, message: "null")]
        }
        var found: [Violation] = []
        var schema = schema
        if let ref = schema["$ref"] as? String {
            let name = ref.hasPrefix("#/$defs/") ? String(ref.dropFirst("#/$defs/".count)) : ""
            guard let target = definitions[name] as? [String: Any] else {
                return [Violation(path: path, message: "$ref \(ref) names no definition")]
            }
            schema.removeValue(forKey: "$ref")
            found += check(instance, against: target, at: path, mode: mode, depth: depth + 1)
        }
        if let kinds = Self.kinds(of: schema), !kinds.contains(where: { Self.matches(instance, kind: $0) }) {
            return found + [Violation(path: path, message: "not \(kinds.joined(separator: " or "))")]
        }
        if let values = schema["enum"] as? [Any], !values.contains(where: { Self.equal($0, instance) }) {
            found.append(Violation(path: path, message: "\(Self.text(instance)) is none of \(Self.text(values))"))
        }
        found += bounds(instance, schema, at: path)
        if let object = instance as? [String: Any] {
            found += check(object: object, against: schema, at: path, mode: mode, depth: depth)
        }
        if let array = instance as? [Any] {
            if let items = schema["items"] as? [String: Any] {
                for (index, item) in array.enumerated() {
                    found += check(item, against: items, at: "\(path)[\(index)]", mode: mode, depth: depth + 1)
                }
            }
            if schema["uniqueItems"] as? Bool == true {
                let texts = array.map(Self.text)
                if Set(texts).count != texts.count {
                    found.append(Violation(path: path, message: "items repeat"))
                }
            }
        }
        if let branches = schema["oneOf"] as? [[String: Any]] {
            let passing = branches.filter {
                check(instance, against: $0, at: path, mode: mode, depth: depth + 1).isEmpty
            }
            if passing.count != 1 {
                found.append(Violation(path: path, message: "matches \(passing.count) of oneOf's branches, not 1"))
            }
        }
        if let branches = schema["anyOf"] as? [[String: Any]] {
            let failures = branches.map { check(instance, against: $0, at: path, mode: mode, depth: depth + 1) }
            if !failures.contains(where: \.isEmpty) {
                let closest = failures.min { $0.count < $1.count } ?? []
                found.append(Violation(path: path, message: "matches none of anyOf's branches"))
                found += closest
            }
        }
        return found
    }

    private func check(
        object: [String: Any], against schema: [String: Any], at path: String, mode: Mode, depth: Int
    ) -> [Violation] {
        var found: [Violation] = []
        let properties = schema["properties"] as? [String: Any] ?? [:]
        for name in schema["required"] as? [String] ?? [] where object[name] == nil {
            found.append(Violation(path: path, message: "\(name) is missing"))
        }
        let names = schema["propertyNames"] as? [String: Any]
        for key in object.keys.sorted() {
            let value = object[key] ?? NSNull()
            let here = "\(path).\(key)"
            if let names {
                found += check(key, against: names, at: here, mode: mode, depth: depth + 1)
            }
            if let property = properties[key] as? [String: Any] {
                found += check(value, against: property, at: here, mode: mode, depth: depth + 1)
            } else if let others = schema["additionalProperties"] as? [String: Any] {
                found += check(value, against: others, at: here, mode: mode, depth: depth + 1)
            } else if schema["additionalProperties"] as? Bool == false
                || (mode == .strict && Self.describesObject(schema))
            {
                found.append(Violation(path: here, message: "not in the schema"))
            } else if Self.describesObject(schema) {
                found += Self.nulls(in: value, at: here)
            }
        }
        return found
    }

    // A schema that says what an object holds; one with `oneOf` or `anyOf` and no properties leaves it to its branches.
    private static func describesObject(_ schema: [String: Any]) -> Bool {
        if schema["properties"] == nil, schema["oneOf"] != nil || schema["anyOf"] != nil {
            return false
        }
        return schema["properties"] != nil || schema["required"] != nil
            || (kinds(of: schema)?.contains("object") ?? false)
    }

    private func bounds(_ instance: Any, _ schema: [String: Any], at path: String) -> [Violation] {
        var found: [Violation] = []
        if let number = instance as? NSNumber, !Self.isBool(number) {
            if let minimum = schema["minimum"] as? NSNumber, number.doubleValue < minimum.doubleValue {
                found.append(Violation(path: path, message: "\(number) is below \(minimum)"))
            }
            if let maximum = schema["maximum"] as? NSNumber, number.doubleValue > maximum.doubleValue {
                found.append(Violation(path: path, message: "\(number) is above \(maximum)"))
            }
            if let step = schema["multipleOf"] as? NSNumber, step.int64Value > 0,
                number.int64Value % step.int64Value != 0 || number.doubleValue != Double(number.int64Value)
            {
                found.append(Violation(path: path, message: "\(number) is no multiple of \(step)"))
            }
        }
        if let text = instance as? String {
            if let pattern = schema["pattern"] as? String,
                (try? NSRegularExpression(pattern: pattern))?.firstMatch(
                    in: text, range: NSRange(text.startIndex..., in: text)) == nil
            {
                found.append(Violation(path: path, message: "\(Self.text(text)) doesn't match \(pattern)"))
            }
            if let longest = schema["maxLength"] as? Int, text.unicodeScalars.count > longest {
                found.append(Violation(path: path, message: "longer than \(longest)"))
            }
        }
        if let array = instance as? [Any] {
            if let least = schema["minItems"] as? Int, array.count < least {
                found.append(Violation(path: path, message: "\(array.count) items, fewer than \(least)"))
            }
            if let most = schema["maxItems"] as? Int, array.count > most {
                found.append(Violation(path: path, message: "\(array.count) items, more than \(most)"))
            }
        }
        return found
    }

    private static func nulls(in value: Any, at path: String) -> [Violation] {
        switch value {
        case is NSNull: [Violation(path: path, message: "null")]
        case let object as [String: Any]: object.flatMap { nulls(in: $0.value, at: "\(path).\($0.key)") }
        case let array as [Any]: array.enumerated().flatMap { nulls(in: $0.element, at: "\(path)[\($0.offset)]") }
        default: []
        }
    }

    static func kinds(of schema: [String: Any]) -> [String]? {
        (schema["type"] as? [String]) ?? (schema["type"] as? String).map { [$0] }
    }

    static func matches(_ instance: Any, kind: String) -> Bool {
        switch kind {
        case "object": instance is [String: Any]
        case "array": instance is [Any]
        case "string": instance is String
        case "boolean": (instance as? NSNumber).map(isBool) ?? false
        case "number": (instance as? NSNumber).map { !isBool($0) } ?? false
        case "integer":
            (instance as? NSNumber).map { !isBool($0) && $0.doubleValue.rounded() == $0.doubleValue } ?? false
        default: false
        }
    }

    static func isBool(_ number: NSNumber) -> Bool {
        CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    static func equal(_ a: Any, _ b: Any) -> Bool {
        text(a) == text(b)
    }

    static func text(_ value: Any) -> String {
        guard JSONSerialization.isValidJSONObject([value]),
            let data = try? JSONSerialization.data(withJSONObject: [value], options: [.sortedKeys, .fragmentsAllowed])
        else { return "\(value)" }
        return String(String(decoding: data, as: UTF8.self).dropFirst().dropLast())
    }
}
