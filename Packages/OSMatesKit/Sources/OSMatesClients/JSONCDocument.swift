import Foundation

// JSON with `//` and `/* */` comments and trailing commas, as VS Code, Zed and Gemini CLI read it.
struct JSONCDocument: ConfigurationDocument {
    private struct Member {
        let key: String
        let keyStart: Int
        let valueStart: Int
        let valueEnd: Int
        let comma: Int?
    }

    private struct Object {
        let open: Int
        let close: Int
        let members: [Member]
    }

    private var bytes: [UInt8]

    init(_ text: String) {
        bytes = Array(text.utf8)
    }

    var text: String {
        String(decoding: bytes, as: UTF8.self)
    }

    func entryText(at path: [String]) throws -> String? {
        guard let member = try locate(path).member else { return nil }
        let start = bytes.startsLine(member.keyStart) ? bytes.lineStart(of: member.keyStart) : member.keyStart
        return String(decoding: bytes[start..<member.valueEnd], as: UTF8.self)
    }

    func entry(at path: [String]) throws -> ConfigValue? {
        guard let member = try locate(path).member else { return nil }
        let value = Data(bytes[member.valueStart..<member.valueEnd])
        let object = try? JSONSerialization.jsonObject(with: value, options: [.json5Allowed, .fragmentsAllowed])
        return object.flatMap(ConfigValue.init(json:))
    }

    mutating func setEntry(_ value: ConfigValue, at path: [String]) throws {
        let (objects, member) = try locate(path)
        let unit = indentationUnit(of: objects.first)
        if let member {
            let indentation = indentation(ofLineAt: member.keyStart)
            bytes.replaceSubrange(
                member.valueStart..<member.valueEnd, with: value.json(indentedBy: unit, at: indentation).utf8)
        } else if let object = objects.last {
            let depth = objects.count - 1
            insert(path[depth], .nested(value, under: path[(depth + 1)...]), into: object, unit: unit)
        } else {
            let document = Array((ConfigValue.nested(value, under: path).json(indentedBy: unit) + "\n").utf8)
            if bytes.allSatisfy(\.isWhitespace) {
                bytes = document
            } else {
                bytes += (bytes.last == .newline ? [] : [.newline]) + document
            }
        }
    }

    mutating func removeEntry(at path: [String]) throws {
        let (objects, member) = try locate(path)
        guard let member, let object = objects.last,
            let index = object.members.firstIndex(where: { $0.keyStart == member.keyStart })
        else { return }
        var start = member.keyStart
        var end = member.comma.map { $0 + 1 } ?? member.valueEnd
        let lineEnd = bytes.skippingBlanks(from: endOfLineComments(from: end))
        if bytes.startsLine(start), lineEnd == bytes.count || bytes[lineEnd] == .newline {
            start = bytes.lineStart(of: start)
            end = min(lineEnd + 1, bytes.count)
        } else if member.comma != nil {
            end = bytes.skippingBlanks(from: end)
        } else {
            while start > 0, bytes[start - 1].isBlank { start -= 1 }
        }
        bytes.removeSubrange(start..<end)
        // The last member goes with the comma before it, which would otherwise trail.
        if member.comma == nil, index > 0, let comma = object.members[index - 1].comma {
            bytes.remove(at: comma)
        }
    }

    private func locate(_ path: [String]) throws -> (objects: [Object], member: Member?) {
        guard var object = try root() else { return ([], nil) }
        var objects = [object]
        for (depth, key) in path.enumerated() {
            guard let member = object.members.last(where: { $0.key == key }) else { break }
            if depth == path.count - 1 { return (objects, member) }
            guard bytes[member.valueStart] == .openBrace else {
                throw SyntaxError("\(key) is not an object", at: member.valueStart, in: bytes)
            }
            object = try self.object(at: member.valueStart)
            objects.append(object)
        }
        return (objects, nil)
    }

    private mutating func insert(_ key: String, _ value: ConfigValue, into object: Object, unit: String) {
        let outer = indentation(ofLineAt: object.open)
        var inner = outer + unit
        var position = object.open + 1
        var comma: Int?
        if let last = object.members.last {
            if bytes.startsLine(last.keyStart) {
                inner = indentation(ofLineAt: last.keyStart)
            }
            if let separator = last.comma {
                position = separator + 1
            } else {
                position = last.valueEnd
                comma = last.valueEnd
            }
        } else if bytes.startsLine(object.close) {
            // After any comments in the empty object.
            position = bytes.lineStart(of: object.close) - 1
        }
        position = endOfLineComments(from: position)
        let end = bytes.skippingBlanks(from: position)
        var text = "\n" + inner + ConfigValue.string(key).json(indentedBy: nil) + ": "
        text += value.json(indentedBy: unit, at: inner)
        if end < bytes.count, bytes[end] == .closeBrace {
            text += "\n" + outer
        }
        bytes.replaceSubrange(position..<end, with: text.utf8)
        if let comma {
            bytes.insert(.comma, at: comma)
        }
    }

    private func indentationUnit(of root: Object?) -> String {
        guard let first = root?.members.first, bytes.startsLine(first.keyStart) else { return "  " }
        let indentation = indentation(ofLineAt: first.keyStart)
        return indentation.isEmpty ? "  " : indentation
    }

    private func indentation(ofLineAt index: Int) -> String {
        let start = bytes.lineStart(of: index)
        let end = bytes[start...].firstIndex { $0 != .space && $0 != .tab } ?? bytes.count
        return String(decoding: bytes[start..<end], as: UTF8.self)
    }

    // Skips the blanks and comments that follow `index` on its line, which belong with what precedes them.
    private func endOfLineComments(from index: Int) -> Int {
        var position = index
        while true {
            let next = bytes.skippingBlanks(from: position)
            guard next + 1 < bytes.count, bytes[next] == .slash,
                bytes[next + 1] == .slash || bytes[next + 1] == .asterisk,
                let end = try? endOfComment(at: next)
            else { return position }
            position = end
        }
    }

    private func root() throws -> Object? {
        let start = bytes.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0
        let index = try skipTrivia(from: start)
        guard index < bytes.count else { return nil }
        guard bytes[index] == .openBrace else {
            throw SyntaxError("the file does not hold a JSON object", at: index, in: bytes)
        }
        return try object(at: index)
    }

    private func object(at open: Int) throws -> Object {
        var members: [Member] = []
        var index = try skipTrivia(from: open + 1)
        while index < bytes.count, bytes[index] != .closeBrace {
            guard bytes[index] == .quote else { throw SyntaxError("expected a key in quotes", at: index, in: bytes) }
            let keyStart = index
            let keyEnd = try endOfString(at: keyStart)
            let key = try decodedString(keyStart..<keyEnd)
            let colon = try skipTrivia(from: keyEnd)
            guard colon < bytes.count, bytes[colon] == .colon else {
                throw SyntaxError("expected a colon after \"\(key)\"", at: colon, in: bytes)
            }
            let valueStart = try skipTrivia(from: colon + 1)
            let valueEnd = try endOfValue(at: valueStart)
            index = try skipTrivia(from: valueEnd)
            var comma: Int?
            if index < bytes.count, bytes[index] == .comma {
                comma = index
                index = try skipTrivia(from: index + 1)
            } else if index < bytes.count, bytes[index] != .closeBrace {
                throw SyntaxError("expected a comma or a closing brace", at: index, in: bytes)
            }
            members.append(
                Member(key: key, keyStart: keyStart, valueStart: valueStart, valueEnd: valueEnd, comma: comma))
        }
        guard index < bytes.count else { throw SyntaxError("an object is not closed", at: open, in: bytes) }
        return Object(open: open, close: index, members: members)
    }

    private func endOfValue(at index: Int) throws -> Int {
        guard index < bytes.count else { throw SyntaxError("expected a value", at: index, in: bytes) }
        switch bytes[index] {
        case .quote:
            return try endOfString(at: index)
        case .openBrace:
            return try object(at: index).close + 1
        case .openBracket:
            var position = try skipTrivia(from: index + 1)
            while position < bytes.count, bytes[position] != .closeBracket {
                position = try skipTrivia(from: endOfValue(at: position))
                if position < bytes.count, bytes[position] == .comma {
                    position = try skipTrivia(from: position + 1)
                } else if position < bytes.count, bytes[position] != .closeBracket {
                    throw SyntaxError("expected a comma or a closing bracket", at: position, in: bytes)
                }
            }
            guard position < bytes.count else { throw SyntaxError("an array is not closed", at: index, in: bytes) }
            return position + 1
        default:
            let delimiters: [UInt8] = [.comma, .colon, .slash, .closeBrace, .closeBracket]
            let end = bytes[index...].firstIndex { $0.isWhitespace || delimiters.contains($0) } ?? bytes.count
            guard end > index else { throw SyntaxError("expected a value", at: index, in: bytes) }
            return end
        }
    }

    private func endOfString(at index: Int) throws -> Int {
        var position = index + 1
        while position < bytes.count, bytes[position] != .newline {
            switch bytes[position] {
            case .backslash: position += 2
            case .quote: return position + 1
            default: position += 1
            }
        }
        throw SyntaxError("a string is not closed", at: index, in: bytes)
    }

    private func decodedString(_ range: Range<Int>) throws -> String {
        let contents = bytes[(range.lowerBound + 1)..<(range.upperBound - 1)]
        guard contents.contains(.backslash) else { return String(decoding: contents, as: UTF8.self) }
        guard
            let string = try? JSONSerialization.jsonObject(
                with: Data(bytes[range]), options: .fragmentsAllowed) as? String
        else { throw SyntaxError("a key is not a valid string", at: range.lowerBound, in: bytes) }
        return string
    }

    private func skipTrivia(from index: Int) throws -> Int {
        var position = index
        while position < bytes.count {
            if bytes[position].isWhitespace {
                position += 1
            } else if position + 1 < bytes.count, bytes[position] == .slash,
                bytes[position + 1] == .slash || bytes[position + 1] == .asterisk
            {
                position = try endOfComment(at: position)
            } else {
                break
            }
        }
        return position
    }

    // `index` is at the comment's first slash; a line comment ends before its newline.
    private func endOfComment(at index: Int) throws -> Int {
        if bytes[index + 1] == .slash {
            return bytes[index...].firstIndex(of: .newline) ?? bytes.count
        }
        var position = index + 2
        while position + 1 < bytes.count {
            if bytes[position] == .asterisk, bytes[position + 1] == .slash { return position + 2 }
            position += 1
        }
        throw SyntaxError("a comment is not closed", at: index, in: bytes)
    }
}
