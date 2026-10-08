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

// The escapes JSON strings and TOML basic strings share.
private func quoted(_ value: String) -> String {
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
        case _ where scalar.value < 0x20 || scalar.value == 0x7F: result += String(format: "\\u%04X", scalar.value)
        default: result.unicodeScalars.append(scalar)
        }
    }
    return result + "\""
}
