import Foundation

enum ConfigValue: Sendable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case array([ConfigValue])
    case object([(key: String, value: ConfigValue)])

    init?(json object: Any) {
        switch object {
        case let string as String:
            self = .string(string)
        case let number as NSNumber:
            self = CFGetTypeID(number) == CFBooleanGetTypeID() ? .bool(number.boolValue) : .number(number.doubleValue)
        case let array as [Any]:
            let items = array.compactMap(ConfigValue.init(json:))
            guard items.count == array.count else { return nil }
            self = .array(items)
        case let dictionary as [String: Any]:
            var members: [(key: String, value: ConfigValue)] = []
            for (key, value) in dictionary {
                guard let value = ConfigValue(json: value) else { return nil }
                members.append((key, value))
            }
            self = .object(members)
        default:
            return nil
        }
    }

    subscript(key: String) -> ConfigValue? {
        guard case .object(let members) = self else { return nil }
        return members.last { $0.key == key }?.value
    }

    var string: String? {
        guard case .string(let value) = self else { return nil }
        return value
    }

    var strings: [String]? {
        guard case .array(let items) = self else { return nil }
        let strings = items.compactMap(\.string)
        return strings.count == items.count ? strings : nil
    }

    func json(indentedBy unit: String?, at indentation: String = "") -> String {
        switch self {
        case .string(let value):
            return quoted(value)
        case .number(let value):
            return "\(value)"
        case .bool(let value):
            return value ? "true" : "false"
        case .array(let items):
            return "[" + items.map { $0.json(indentedBy: nil) }.joined(separator: ", ") + "]"
        case .object(let members):
            guard let unit, !members.isEmpty else {
                let inline = members.map { quoted($0.key) + ": " + $0.value.json(indentedBy: nil) }
                return "{" + inline.joined(separator: ", ") + "}"
            }
            let inner = indentation + unit
            let lines = members.map { inner + quoted($0.key) + ": " + $0.value.json(indentedBy: unit, at: inner) }
            return "{\n" + lines.joined(separator: ",\n") + "\n" + indentation + "}"
        }
    }

    func tomlTable(at path: [String]) -> String {
        guard case .object(let members) = self else { return "" }
        return "[\(path.joined(separator: "."))]\n" + members.map { "\($0.key) = \($0.value.toml)\n" }.joined()
    }

    var toml: String {
        switch self {
        case .string(let value):
            quoted(value)
        case .number(let value):
            "\(value)"
        case .bool(let value):
            value ? "true" : "false"
        case .array(let items):
            "[" + items.map(\.toml).joined(separator: ", ") + "]"
        case .object(let members):
            "{ " + members.map { "\($0.key) = \($0.value.toml)" }.joined(separator: ", ") + " }"
        }
    }

    // `key:` with a non-empty object's members below it, one `unit` deeper, and any other value on the key's line.
    func yaml(key: String, at indentation: String, unit: String) -> String {
        guard case .object(let members) = self, !members.isEmpty else {
            return indentation + key + ": " + yamlInline + "\n"
        }
        return indentation + key + ":\n"
            + members.map { $0.value.yaml(key: $0.key, at: indentation + unit, unit: unit) }.joined()
    }

    private var yamlInline: String {
        switch self {
        case .string(let value):
            yamlQuoted(value)
        case .number(let value):
            "\(value)"
        case .bool(let value):
            value ? "true" : "false"
        case .array(let items):
            "[" + items.map(\.yamlInline).joined(separator: ", ") + "]"
        case .object(let members):
            "{" + members.map { $0.key + ": " + $0.value.yamlInline }.joined(separator: ", ") + "}"
        }
    }

    // Each value of an object that is not itself a non-empty object, with the keys that reach it.
    var leaves: [(path: [String], value: ConfigValue)] {
        guard case .object(let members) = self, !members.isEmpty else { return [([], self)] }
        return members.flatMap { member in member.value.leaves.map { ([member.key] + $0.path, $0.value) } }
    }

    static func nested(_ value: ConfigValue, under path: some Collection<String>) -> ConfigValue {
        path.reversed().reduce(value) { .object([(key: $1, value: $0)]) }
    }
}

extension ConfigValue: Equatable {
    static func == (lhs: ConfigValue, rhs: ConfigValue) -> Bool {
        switch (lhs, rhs) {
        case (.string(let left), .string(let right)):
            left == right
        case (.number(let left), .number(let right)):
            left == right
        case (.bool(let left), .bool(let right)):
            left == right
        case (.array(let left), .array(let right)):
            left == right
        case (.object(let left), .object(let right)):
            dictionary(left) == dictionary(right)
        default:
            false
        }
    }

    private static func dictionary(_ members: [(key: String, value: ConfigValue)]) -> [String: ConfigValue] {
        Dictionary(members.map { ($0.key, $0.value) }, uniquingKeysWith: { $1 })
    }
}

// The escapes JSON strings, TOML basic strings and YAML double-quoted strings share.
private func quoted(_ value: String, escaping escaped: (Unicode.Scalar) -> Bool = { _ in false }) -> String {
    var result = "\""
    for scalar in value.unicodeScalars {
        switch scalar {
        case "\"": result += "\\\""
        case "\\": result += "\\\\"
        case "\n": result += "\\n"
        case "\r": result += "\\r"
        case "\t": result += "\\t"
        case "\u{8}": result += "\\b"
        case "\u{C}": result += "\\f"
        case _ where scalar.value < 0x20 || scalar.value == 0x7F || escaped(scalar):
            result += String(format: "\\u%04X", scalar.value)
        default: result.unicodeScalars.append(scalar)
        }
    }
    return result + "\""
}

// YAML 1.1 forbids these characters or reads them as line breaks (5.1, 5.2, 5.4).
private func yamlQuoted(_ value: String) -> String {
    quoted(value) { (0x80...0x9F).contains($0.value) || [0x2028, 0x2029, 0xFEFF, 0xFFFE, 0xFFFF].contains($0.value) }
}
