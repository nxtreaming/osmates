import Foundation
import OSMatesDomain

// An entry is a table such as `[mcp_servers.osmates]` together with its sub-tables.
struct TOMLDocument: ConfigurationDocument {
    private struct Section {
        let path: [String]
        let start: Int
        let bodyStart: Int
        // Trailing blank and comment lines belong with the next table.
        var end: Int
    }

    private var bytes: [UInt8]

    init(_ text: String) {
        bytes = Array(text.utf8)
    }

    var text: String {
        String(decoding: bytes, as: UTF8.self)
    }

    func entryText(at path: [String]) throws -> String? {
        let sections = try sections(under: path)
        guard !sections.isEmpty else { return nil }
        return sections.map { String(decoding: bytes[$0.start..<$0.end], as: UTF8.self) }.joined()
    }

    func entry(at path: [String]) throws -> ConfigValue? {
        let sections = try sections(under: path)
        guard !sections.isEmpty else { return nil }
        var members: [(key: String, value: ConfigValue)] = []
        for section in sections {
            let values = try keyValues(in: section)
            if section.path == path {
                members += values
            } else {
                members.append((section.path.dropFirst(path.count).joined(separator: "."), .object(values)))
            }
        }
        return .object(members)
    }

    mutating func setEntry(_ value: ConfigValue, at path: [String]) throws {
        let table = Array(value.tomlTable(at: path).utf8)
        let sections = try sections(under: path)
        guard let first = sections.first else {
            if bytes.allSatisfy(\.isWhitespace) {
                bytes = table
                return
            }
            if bytes.last != .newline { bytes.append(.newline) }
            if !bytes.endsWithBlankLine { bytes.append(.newline) }
            bytes += table
            return
        }
        for section in sections.dropFirst().reversed() {
            remove(section)
        }
        bytes.replaceSubrange(first.start..<first.end, with: table)
    }

    mutating func removeEntry(at path: [String]) throws {
        for section in try sections(under: path).reversed() {
            remove(section)
        }
    }

    // Keeps one blank line between the tables on either side.
    private mutating func remove(_ section: Section) {
        var start = section.start
        var end = section.end
        if start == 0 || bytes[..<start].endsWithBlankLine {
            while let next = endOfBlankLine(at: end) { end = next }
        }
        if end == bytes.count {
            while start > 0, bytes[..<start].endsWithBlankLine { start -= 1 }
        }
        bytes.removeSubrange(start..<end)
    }

    private func sections(under path: [String]) throws -> [Section] {
        try sections().filter { $0.path.starts(with: path) }
    }

    private func sections() throws -> [Section] {
        var sections: [Section] = []
        var index = 0
        var depth = 0
        var hasContent = false
        var atLineStart = true
        while index < bytes.count {
            if atLineStart {
                atLineStart = false
                let first = bytes.skippingBlanks(from: index)
                if depth == 0, first < bytes.count, bytes[first] == .openBracket {
                    let (path, end) = try header(at: first)
                    sections.append(Section(path: path, start: index, bodyStart: end, end: end))
                    index = end
                    hasContent = true
                    continue
                }
            }
            switch bytes[index] {
            case .newline:
                if hasContent, !sections.isEmpty { sections[sections.count - 1].end = index + 1 }
                hasContent = false
                atLineStart = true
                index += 1
            case .hash:
                index = bytes[index...].firstIndex(of: .newline) ?? bytes.count
            case .quote, .apostrophe:
                index = try endOfString(at: index)
                hasContent = true
            case .openBracket, .openBrace:
                depth += 1
                hasContent = true
                index += 1
            case .closeBracket, .closeBrace:
                depth = max(0, depth - 1)
                hasContent = true
                index += 1
            case let byte where byte.isBlank:
                index += 1
            default:
                hasContent = true
                index += 1
            }
        }
        if hasContent, !sections.isEmpty { sections[sections.count - 1].end = bytes.count }
        return sections
    }

    private func header(at index: Int) throws -> (path: [String], end: Int) {
        let isArray = index + 1 < bytes.count && bytes[index + 1] == .openBracket
        let (path, close) = try keyPath(from: index + (isArray ? 2 : 1), until: .closeBracket)
        return (path, close + (isArray ? 2 : 1))
    }

    private func keyPath(from index: Int, until terminator: UInt8) throws -> (path: [String], end: Int) {
        var path: [String] = []
        var key: [UInt8] = []
        var position = index
        while position < bytes.count, bytes[position] != .newline {
            switch bytes[position] {
            case terminator:
                path.append(trimmed(key))
                return (path, position)
            case .quote, .apostrophe:
                let end = try endOfString(at: position)
                key += bytes[(position + 1)..<(end - 1)]
                position = end
            case .dot:
                path.append(trimmed(key))
                key = []
                position += 1
            default:
                key.append(bytes[position])
                position += 1
            }
        }
        throw SyntaxError("expected \(Character(Unicode.Scalar(terminator)))", at: position, in: bytes)
    }

    private func trimmed(_ key: [UInt8]) -> String {
        String(decoding: key, as: UTF8.self).trimmingCharacters(in: .whitespaces)
    }

    private func keyValues(in section: Section) throws -> [(key: String, value: ConfigValue)] {
        var members: [(key: String, value: ConfigValue)] = []
        var position = skipTrivia(from: section.bodyStart)
        while position < section.end {
            let (key, equals) = try keyPath(from: position, until: .equals)
            let (value, end) = try value(at: bytes.skippingBlanks(from: equals + 1))
            members.append((key.joined(separator: "."), value))
            position = skipTrivia(from: end)
        }
        return members
    }

    private func value(at index: Int) throws -> (value: ConfigValue, end: Int) {
        guard index < bytes.count else { throw SyntaxError("expected a value", at: index, in: bytes) }
        switch bytes[index] {
        case .quote, .apostrophe:
            let end = try endOfString(at: index)
            return (.string(stringValue(index..<end)), end)
        case .openBracket:
            var items: [ConfigValue] = []
            var position = skipTrivia(from: index + 1)
            while position < bytes.count, bytes[position] != .closeBracket {
                let (item, end) = try value(at: position)
                items.append(item)
                position = skipTrivia(from: end)
                if position < bytes.count, bytes[position] == .comma { position = skipTrivia(from: position + 1) }
            }
            guard position < bytes.count else { throw SyntaxError("an array is not closed", at: index, in: bytes) }
            return (.array(items), position + 1)
        case .openBrace:
            var members: [(key: String, value: ConfigValue)] = []
            var position = bytes.skippingBlanks(from: index + 1)
            while position < bytes.count, bytes[position] != .closeBrace {
                let (key, equals) = try keyPath(from: position, until: .equals)
                let (member, end) = try value(at: bytes.skippingBlanks(from: equals + 1))
                members.append((key.joined(separator: "."), member))
                position = bytes.skippingBlanks(from: end)
                if position < bytes.count, bytes[position] == .comma {
                    position = bytes.skippingBlanks(from: position + 1)
                }
            }
            guard position < bytes.count else { throw SyntaxError("a table is not closed", at: index, in: bytes) }
            return (.object(members), position + 1)
        default:
            let delimiters: [UInt8] = [.comma, .hash, .closeBracket, .closeBrace]
            let end = bytes[index...].firstIndex { $0.isWhitespace || delimiters.contains($0) } ?? bytes.count
            guard end > index else { throw SyntaxError("expected a value", at: index, in: bytes) }
            let token = String(decoding: bytes[index..<end], as: UTF8.self)
            // Dates and other values osmates never writes stay as their text.
            let value: ConfigValue =
                switch token {
                case "true": .bool(true)
                case "false": .bool(false)
                default: Double(token.replacingOccurrences(of: "_", with: "")).map(ConfigValue.number) ?? .string(token)
                }
            return (value, end)
        }
    }

    private func stringValue(_ range: Range<Int>) -> String {
        let delimiter = bytes[range.lowerBound]
        let isMultiline = range.count >= 6 && bytes[range.lowerBound + 1] == delimiter
        let width = isMultiline ? 3 : 1
        var contents = bytes[(range.lowerBound + width)..<(range.upperBound - width)]
        if isMultiline, contents.first == .newline { contents = contents.dropFirst() }
        let text = String(decoding: contents, as: UTF8.self)
        return delimiter == .quote ? unescaped(text) : text
    }

    private func unescaped(_ text: String) -> String {
        var result = ""
        var scalars = text.unicodeScalars.makeIterator()
        while let scalar = scalars.next() {
            guard scalar == "\\", let escape = scalars.next() else {
                result.unicodeScalars.append(scalar)
                continue
            }
            switch escape {
            case "b": result += "\u{8}"
            case "t": result += "\t"
            case "n": result += "\n"
            case "f": result += "\u{C}"
            case "r": result += "\r"
            case "e": result += "\u{1B}"
            case "u", "U":
                let hex = (0..<(escape == "u" ? 4 : 8)).compactMap { _ in scalars.next() }
                let digits = String(String.UnicodeScalarView(hex))
                if digits.isASCIIHex(count: 1..., allowingUppercase: true), let code = UInt32(digits, radix: 16),
                    let decoded = Unicode.Scalar(code)
                {
                    result.unicodeScalars.append(decoded)
                }
            default: result.unicodeScalars.append(escape)
            }
        }
        return result
    }

    private func endOfString(at index: Int) throws -> Int {
        let delimiter = bytes[index]
        let isMultiline = bytes[index...].starts(with: [delimiter, delimiter, delimiter])
        var position = index + (isMultiline ? 3 : 1)
        while position < bytes.count {
            let byte = bytes[position]
            if byte == .backslash, delimiter == .quote {
                position += 2
            } else if !isMultiline, byte == delimiter {
                return position + 1
            } else if isMultiline, bytes[position...].starts(with: [delimiter, delimiter, delimiter]) {
                return position + 3
            } else if !isMultiline, byte == .newline {
                break
            } else {
                position += 1
            }
        }
        throw SyntaxError("a string is not closed", at: index, in: bytes)
    }

    private func skipTrivia(from index: Int) -> Int {
        var position = index
        while position < bytes.count {
            if bytes[position].isWhitespace {
                position += 1
            } else if bytes[position] == .hash {
                position = bytes[position...].firstIndex(of: .newline) ?? bytes.count
            } else {
                break
            }
        }
        return position
    }

    private func endOfBlankLine(at index: Int) -> Int? {
        let end = bytes.skippingBlanks(from: index)
        guard end < bytes.count, bytes[end] == .newline else { return nil }
        return end + 1
    }
}
