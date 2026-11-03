import Foundation
import OSMatesDomain

// Block YAML edited in place: only the lines of the value at `path` change.
struct YAMLDocument: ConfigurationDocument {
    private struct Line {
        enum Kind {
            case blank, comment, content
        }

        let start: Int
        // The newline, or the end of the text.
        let end: Int
        // Leading spaces only: a tab never indents.
        let indentation: Int
        // The first byte that is neither a space nor a tab.
        let first: Int
        let kind: Kind
    }

    // A `key:` line of a block mapping and the lines its value spans.
    private struct Member {
        let key: String
        let line: Int
        let indentation: Int
        let colon: Int
        // After the colon, up to a comment or past a closing quote or bracket on a later line; empty when it is below.
        let inline: Range<Int>
        // The line `inline` ends on.
        let inlineEnd: Int
        // The span's last line that is not blank, unless a `+` block scalar keeps it.
        var last: Int
    }

    // A `|` or `>` value: its text is deeper than the column of its key or `- `.
    private struct BlockScalar {
        let owner: Int
        // `+`: the blank lines at its end are its own.
        let keepsBlankLines: Bool
    }

    // A block mapping's members, none for an empty one, and the member whose value it is, nil at the top.
    private struct Mapping {
        let owner: Member?
        let indentation: Int?
        let members: [Member]
    }

    // What a path reaches from the top: one more mapping than members when a key is missing.
    private struct Walk {
        var mappings: [Mapping]
        var members: [Member]
    }

    private var bytes: [UInt8]

    init(_ text: String) {
        bytes = Array(text.utf8)
    }

    var text: String {
        String(decoding: bytes, as: UTF8.self)
    }

    func entryText(at path: [String]) throws -> String? {
        let lines = lines()
        guard let member = try found(path, in: lines) else { return nil }
        return String(decoding: bytes[lines[member.line].start..<next(lines[member.last])], as: UTF8.self)
    }

    func entry(at path: [String]) throws -> ConfigValue? {
        let lines = lines()
        return try found(path, in: lines).flatMap { value(of: $0, in: lines) }
    }

    mutating func setEntry(_ value: ConfigValue, at path: [String]) throws {
        let lines = lines()
        let walk = try walk(path, in: lines)
        let unit = String(repeating: " ", count: indentationUnit(of: walk.mappings[0], in: lines))
        if walk.members.count == path.count, let member = walk.members.last {
            try refuseAnchors(in: lines, member.line...member.last)
            bytes.replaceSubrange(
                lines[member.line].start..<next(lines[member.last]),
                with: value.yaml(key: member.key, at: spaces(member.indentation), unit: unit).utf8)
            return
        }
        let depth = walk.members.count
        let missing = ConfigValue.nested(value, under: path[(depth + 1)...])
        let mapping = walk.mappings[depth]
        if mapping.owner != nil, let last = mapping.members.last, let indentation = mapping.indentation {
            insert(missing.yaml(key: path[depth], at: spaces(indentation), unit: unit), at: next(lines[last.last]))
        } else if let owner = mapping.owner {
            // `{}`, `~` or `null` goes, and any comment stays.
            let removed = owner.inline.isEmpty ? 0 : owner.inline.upperBound - owner.colon - 1
            let position = next(lines[owner.line]) - removed
            bytes.removeSubrange((owner.colon + 1)..<(owner.colon + 1 + removed))
            insert(missing.yaml(key: path[depth], at: spaces(owner.indentation) + unit, unit: unit), at: position)
        } else if bytes.allSatisfy(\.isWhitespace) {
            bytes = Array(missing.yaml(key: path[depth], at: "", unit: unit).utf8)
        } else {
            insert(missing.yaml(key: path[depth], at: spaces(mapping.indentation ?? 0), unit: unit), at: bytes.count)
        }
    }

    // Parents left with no member and no comment go too, as `hermes mcp remove` drops an empty `mcp_servers`.
    mutating func removeEntry(at path: [String]) throws {
        let lines = lines()
        guard let member = try found(path, in: lines) else { return }
        try refuseAnchors(in: lines, member.line...member.last)
        var document = self
        document.bytes.removeSubrange(lines[member.line].start..<next(lines[member.last]))
        for depth in (1..<path.count).reversed() {
            let lines = document.lines()
            guard let parent = try document.found(Array(path.prefix(depth)), in: lines),
                try document.mapping(of: parent, in: lines).members.isEmpty,
                !document.holdsComments(parent, in: lines)
            else { break }
            document.bytes.removeSubrange(lines[parent.line].start..<document.next(lines[parent.line]))
        }
        self = document
    }

    private func found(_ path: [String], in lines: [Line]) throws -> Member? {
        let walk = try walk(path, in: lines)
        return walk.members.count == path.count ? walk.members.last : nil
    }

    private func walk(_ path: [String], in lines: [Line]) throws -> Walk {
        var mapping = try root(of: lines)
        var walk = Walk(mappings: [mapping], members: [])
        for (depth, key) in path.enumerated() {
            guard let member = mapping.members.first(where: { $0.key == key }) else { break }
            walk.members.append(member)
            guard depth < path.count - 1 else { break }
            mapping = try self.mapping(of: member, in: lines)
            walk.mappings.append(mapping)
        }
        return walk
    }

    // The top-level mapping, past `%` directives and one `---`.
    private func root(of lines: [Line]) throws -> Mapping {
        var body = 0
        while body < lines.count {
            let line = lines[body]
            if line.kind != .content || (line.first == line.start && bytes[line.first] == .percent) {
                body += 1
            } else {
                if isMarker(line, "---") {
                    let rest = skipBlanks(from: line.start + 3, to: line.end)
                    guard rest == line.end || bytes[rest] == .hash else {
                        throw SyntaxError("expected nothing after --- on this line", at: rest, in: bytes)
                    }
                    body += 1
                }
                break
            }
        }
        guard let first = lines[body...].first(where: { $0.kind == .content }) else {
            return Mapping(owner: nil, indentation: nil, members: [])
        }
        let members = try members(of: nil, in: lines, body..<lines.count, indentation: first.indentation)
        return Mapping(owner: nil, indentation: first.indentation, members: members)
    }

    // What a parent on the path holds: a block mapping below it, or an empty one for no value, `{}`, `~` or `null`.
    private func mapping(of member: Member, in lines: [Line]) throws -> Mapping {
        let below = (member.inlineEnd + 1)..<(member.last + 1)
        let child = lines[below].first { $0.kind == .content }
        if member.inline.isEmpty {
            guard let child else { return Mapping(owner: member, indentation: nil, members: []) }
            guard !isListItem(at: child.first, child.end) else {
                throw SyntaxError("\(member.key) is a list, not a mapping", at: child.first, in: bytes)
            }
            let members = try members(of: member.key, in: lines, below, indentation: child.indentation)
            return Mapping(owner: member, indentation: child.indentation, members: members)
        }
        let value = String(decoding: bytes[member.inline], as: UTF8.self)
        let isEmpty = ["~", "null", "Null", "NULL"].contains(value) || value.wholeMatch(of: /\{[ \t]*\}/) != nil
        guard !isEmpty || child != nil else { return Mapping(owner: member, indentation: nil, members: []) }
        let reason =
            switch bytes[member.inline.lowerBound] {
            case .openBrace: "is an inline mapping, not an indented block"
            case .openBracket: "is a list, not a mapping"
            case .ampersand: "has an anchor, which other lines may use"
            case .asterisk: "is an alias of another node"
            case .exclamation: "has a tag"
            case .pipe, .greaterThan: "is a block of text, not a mapping"
            default: "is a single value, not a mapping"
            }
        throw SyntaxError("\(member.key) \(reason)", at: member.inline.lowerBound, in: bytes)
    }

    // Reads only the lines at the members' indentation or less, never what a member holds below its key.
    private func members(of owner: String?, in lines: [Line], _ range: Range<Int>, indentation: Int) throws -> [Member]
    {
        var members: [Member] = []
        var inList = false
        var scalar: BlockScalar?
        var index = range.lowerBound
        while index < range.upperBound {
            let line = lines[index]
            if let open = scalar, line.kind == .blank || line.indentation > open.owner {
                if line.kind != .blank || open.keepsBlankLines {
                    members[members.count - 1].last = index
                }
                index += 1
                continue
            }
            scalar = nil
            // A line that reads as a comment may be text of a scalar the member holds.
            if line.kind != .blank, line.indentation > indentation, !members.isEmpty {
                members[members.count - 1].last = index
                if line.kind == .content {
                    scalar = blockScalar(on: line)
                }
                index += 1
                continue
            }
            guard line.kind == .content else {
                index += 1
                continue
            }
            if bytes[line.start..<line.first].contains(.tab) {
                throw SyntaxError("a tab indents this line", at: line.start, in: bytes)
            }
            if isMarker(line, "---") || isMarker(line, "...") {
                throw SyntaxError("the file holds a second YAML document", at: line.start, in: bytes)
            }
            guard line.indentation == indentation else {
                throw SyntaxError("the indentation of this line matches no key above it", at: line.first, in: bytes)
            }
            let isTop = owner == nil && members.isEmpty
            if isListItem(at: line.first, line.end) {
                // A list at its key's own indentation, as `key:` then `- item`.
                guard let last = members.last, last.inline.isEmpty,
                    inList || !lines[(last.line + 1)..<(last.last + 1)].contains(where: { $0.kind == .content })
                else {
                    let reason = isTop ? "the top level is a list, not a mapping" : expectedKey(of: owner)
                    throw SyntaxError(reason, at: line.first, in: bytes)
                }
                let end = try endOfValue(at: skipBlanks(from: line.first + 1, to: line.end), lineEnd: line.end)
                let endLine = end > line.end ? self.line(containing: end - 1, in: lines, from: index) : index
                members[members.count - 1].last = endLine
                inList = true
                scalar = blockScalar(on: line)
                index = endLine + 1
                continue
            }
            guard let found = try key(at: line.first, end: line.end) else {
                let reason = isTop ? "the top level is not a block mapping" : expectedKey(of: owner)
                throw SyntaxError(reason, at: line.first, in: bytes)
            }
            let (key, colon) = found
            if members.contains(where: { $0.key == key }) {
                throw SyntaxError("\(key) is set twice", at: line.first, in: bytes)
            }
            let start = skipBlanks(from: colon + 1, to: line.end)
            let end = try endOfValue(at: start, lineEnd: line.end)
            let endLine = end > line.end ? self.line(containing: end - 1, in: lines, from: index) : index
            members.append(
                Member(
                    key: key, line: index, indentation: indentation, colon: colon, inline: start..<max(start, end),
                    inlineEnd: endLine, last: endLine))
            inList = false
            scalar = blockScalar(on: line)
            index = endLine + 1
        }
        return members
    }

    private func expectedKey(of owner: String?) -> String {
        owner.map { "expected a key of \($0) here" } ?? "expected a top-level key here"
    }

    // The key and colon of the `key:` line whose content starts at `start`, or nil for another line.
    private func key(at start: Int, end: Int) throws -> (key: String, colon: Int)? {
        if bytes[start] == .quote || bytes[start] == .apostrophe {
            let close = try endOfQuoted(at: start)
            guard close <= end else { throw SyntaxError("a string is not closed", at: start, in: bytes) }
            let colon = skipBlanks(from: close, to: end)
            guard colon < end, bytes[colon] == .colon, colon + 1 == end || bytes[colon + 1].isBlank,
                let key = quotedScalar(start..<close)
            else { return nil }
            return (key, colon)
        }
        guard startsPlain(at: start, end: end) else { return nil }
        for position in start..<end {
            if bytes[position] == .colon, position + 1 == end || bytes[position + 1].isBlank {
                let key = String(decoding: bytes[start..<position], as: UTF8.self)
                return (key.trimmingCharacters(in: .whitespaces), position)
            }
            if bytes[position] == .hash, position > start, bytes[position - 1].isBlank { return nil }
        }
        return nil
    }

    // Past the closing quote or bracket, maybe on a later line, else before a comment; a lone anchor or tag is a value.
    private func endOfValue(at start: Int, lineEnd: Int) throws -> Int {
        var position = start
        var end = start
        while position < lineEnd, bytes[position] == .ampersand || bytes[position] == .exclamation {
            end = bytes[position..<lineEnd].firstIndex(where: \.isBlank) ?? lineEnd
            position = skipBlanks(from: end, to: lineEnd)
        }
        guard position < lineEnd, bytes[position] != .hash else { return end }
        switch bytes[position] {
        case .quote, .apostrophe:
            return try endOfQuoted(at: position)
        case .openBracket, .openBrace:
            return try scanFlow(at: position).end
        default:
            var end = position
            for index in position..<lineEnd {
                if bytes[index] == .hash, bytes[index - 1].isBlank { break }
                if !bytes[index].isBlank { end = index + 1 }
            }
            return end
        }
    }

    private func endOfQuoted(at index: Int) throws -> Int {
        let delimiter = bytes[index]
        var position = index + 1
        while position < bytes.count {
            if delimiter == .quote, bytes[position] == .backslash {
                position += 2
            } else if bytes[position] == delimiter {
                guard delimiter == .apostrophe, position + 1 < bytes.count, bytes[position + 1] == .apostrophe else {
                    return position + 1
                }
                position += 2
            } else {
                position += 1
            }
        }
        throw SyntaxError("a string is not closed", at: index, in: bytes)
    }

    // The end of the flow list or mapping at `index`, and the first anchor a node in it defines.
    private func scanFlow(at index: Int) throws -> (end: Int, anchor: Int?) {
        var depth = 0
        var position = index
        var nodeStarts = true
        var anchor: Int?
        while position < bytes.count {
            let byte = bytes[position]
            if byte == .openBracket || byte == .openBrace {
                depth += 1
                nodeStarts = true
                position += 1
            } else if byte == .closeBracket || byte == .closeBrace {
                depth -= 1
                position += 1
                if depth == 0 { return (position, anchor) }
                nodeStarts = false
            } else if byte == .comma || byte == .colon {
                nodeStarts = true
                position += 1
            } else if byte == .hash, bytes[position - 1].isWhitespace {
                position = bytes[position...].firstIndex(of: .newline) ?? bytes.count
            } else if byte.isWhitespace {
                position += 1
            } else if nodeStarts, byte == .quote || byte == .apostrophe {
                position = try endOfQuoted(at: position)
                nodeStarts = false
            } else {
                if nodeStarts, byte == .ampersand, anchor == nil { anchor = position }
                nodeStarts = false
                position += 1
            }
        }
        let reason = bytes[index] == .openBracket ? "a list is not closed" : "a mapping is not closed"
        throw SyntaxError(reason, at: index, in: bytes)
    }

    // Nil where any part is a block or multi-line scalar, a null, an anchor, an alias, a tag or a mapping in a list.
    private func value(of member: Member, in lines: [Line]) -> ConfigValue? {
        guard member.inline.isEmpty else {
            guard member.inlineEnd == member.line, endsLine(after: member.inline.upperBound, lines[member.line]),
                !lines[(member.line + 1)..<(member.last + 1)].contains(where: { $0.kind == .content })
            else { return nil }
            return inlineValue(member.inline)
        }
        let below = (member.line + 1)..<(member.last + 1)
        guard let index = below.first(where: { lines[$0].kind == .content }) else { return nil }
        let first = lines[index]
        if isListItem(at: first.first, first.end) {
            return list(in: lines, index..<below.upperBound, indentation: first.indentation)
        }
        guard let members = try? members(of: member.key, in: lines, below, indentation: first.indentation) else {
            return nil
        }
        var object: [(key: String, value: ConfigValue)] = []
        for member in members {
            guard let value = value(of: member, in: lines) else { return nil }
            object.append((member.key, value))
        }
        return .object(object)
    }

    // A block list of values that each fit on their item's line.
    private func list(in lines: [Line], _ range: Range<Int>, indentation: Int) -> ConfigValue? {
        var items: [ConfigValue] = []
        for index in range where lines[index].kind == .content {
            let line = lines[index]
            let start = skipBlanks(from: line.first + 1, to: line.end)
            guard line.indentation == indentation, !bytes[line.start..<line.first].contains(.tab),
                isListItem(at: line.first, line.end), start < line.end, !isListItem(at: start, line.end),
                (try? key(at: start, end: line.end)) == nil,
                let end = try? endOfValue(at: start, lineEnd: line.end), end <= line.end, endsLine(after: end, line),
                let item = inlineValue(start..<end)
            else { return nil }
            items.append(item)
        }
        return .array(items)
    }

    private func inlineValue(_ range: Range<Int>) -> ConfigValue? {
        var position = range.lowerBound
        guard let value = node(&position, range.upperBound, inFlow: false),
            skipBlanks(from: position, to: range.upperBound) == range.upperBound
        else { return nil }
        return value
    }

    private func node(_ position: inout Int, _ end: Int, inFlow: Bool) -> ConfigValue? {
        position = skipBlanks(from: position, to: end)
        guard position < end else { return nil }
        switch bytes[position] {
        case .quote, .apostrophe:
            guard let close = try? endOfQuoted(at: position), close <= end, let string = quotedScalar(position..<close)
            else { return nil }
            position = close
            return .string(string)
        case .openBracket:
            var items: [ConfigValue] = []
            position += 1
            while true {
                position = skipBlanks(from: position, to: end)
                guard position < end else { return nil }
                if bytes[position] == .closeBracket {
                    position += 1
                    return .array(items)
                }
                guard let item = node(&position, end, inFlow: true), separated(&position, end, by: .closeBracket)
                else { return nil }
                items.append(item)
            }
        case .openBrace:
            var members: [(key: String, value: ConfigValue)] = []
            position += 1
            while true {
                position = skipBlanks(from: position, to: end)
                guard position < end else { return nil }
                if bytes[position] == .closeBrace {
                    position += 1
                    return .object(members)
                }
                guard let key = flowKey(&position, end), let value = node(&position, end, inFlow: true),
                    separated(&position, end, by: .closeBrace)
                else { return nil }
                members.append((key, value))
            }
        default:
            guard startsPlain(at: position, end: end) else { return nil }
            let start = position
            var last = position
            while position < end {
                let byte = bytes[position]
                if inFlow, [.comma, .openBracket, .closeBracket, .openBrace, .closeBrace].contains(byte) { break }
                if inFlow, byte == .colon,
                    position + 1 == end || bytes[position + 1].isBlank || bytes[position + 1] == .comma
                {
                    break
                }
                if byte == .hash, bytes[position - 1].isBlank { break }
                if !byte.isBlank { last = position + 1 }
                position += 1
            }
            position = last
            return Self.resolved(String(decoding: bytes[start..<last], as: UTF8.self))
        }
    }

    // A flow mapping's key and its colon.
    private func flowKey(_ position: inout Int, _ end: Int) -> String? {
        let start = position
        var key: String
        if bytes[start] == .quote || bytes[start] == .apostrophe {
            guard let close = try? endOfQuoted(at: start), close <= end, let decoded = quotedScalar(start..<close)
            else { return nil }
            key = decoded
            position = close
        } else {
            guard startsPlain(at: start, end: end) else { return nil }
            while position < end, bytes[position] != .comma, bytes[position] != .closeBrace,
                bytes[position] != .colon || !(position + 1 == end || bytes[position + 1].isBlank)
            {
                position += 1
            }
            key = String(decoding: bytes[start..<position], as: UTF8.self).trimmingCharacters(in: .whitespaces)
        }
        position = skipBlanks(from: position, to: end)
        guard position < end, bytes[position] == .colon else { return nil }
        position += 1
        return key
    }

    // Past the comma after an item, or at the bracket that closes the collection.
    private func separated(_ position: inout Int, _ end: Int, by close: UInt8) -> Bool {
        position = skipBlanks(from: position, to: end)
        guard position < end else { return false }
        if bytes[position] == .comma {
            position += 1
            return true
        }
        return bytes[position] == close
    }

    // A quoted scalar on one line with its escapes, as YAML 1.1 has them; nil for one that spans lines.
    private func quotedScalar(_ range: Range<Int>) -> String? {
        let contents = bytes[(range.lowerBound + 1)..<(range.upperBound - 1)]
        guard !contents.contains(.newline) else { return nil }
        let text = String(decoding: contents, as: UTF8.self)
        guard bytes[range.lowerBound] == .quote else { return text.replacing("''", with: "'") }
        var result = String.UnicodeScalarView()
        var scalars = text.unicodeScalars.makeIterator()
        while let scalar = scalars.next() {
            guard scalar == "\\" else {
                result.append(scalar)
                continue
            }
            guard let escape = scalars.next() else { return nil }
            let digits: Int? =
                switch escape {
                case "x": 2
                case "u": 4
                case "U": 8
                default: nil
                }
            if let digits {
                let hex = String(String.UnicodeScalarView((0..<digits).compactMap { _ in scalars.next() }))
                guard hex.isASCIIHex(count: digits, allowingUppercase: true), let code = UInt32(hex, radix: 16),
                    let decoded = Unicode.Scalar(code)
                else { return nil }
                result.append(decoded)
                continue
            }
            let escapes: [Unicode.Scalar: Unicode.Scalar] = [
                "0": "\u{0}", "a": "\u{7}", "b": "\u{8}", "t": "\t", "\t": "\t", "n": "\n", "v": "\u{B}", "f": "\u{C}",
                "r": "\r", "e": "\u{1B}", " ": " ", "\"": "\"", "/": "/", "\\": "\\", "N": "\u{85}", "_": "\u{A0}",
                "L": "\u{2028}", "P": "\u{2029}",
            ]
            guard let decoded = escapes[escape] else { return nil }
            result.append(decoded)
        }
        return String(result)
    }

    // A plain scalar typed as YAML 1.1 types it, nil for a null.
    private static func resolved(_ text: String) -> ConfigValue? {
        switch text {
        case "", "~", "null", "Null", "NULL": nil
        case "y", "Y", "yes", "Yes", "YES", "true", "True", "TRUE", "on", "On", "ON": .bool(true)
        case "n", "N", "no", "No", "NO", "false", "False", "FALSE", "off", "Off", "OFF": .bool(false)
        default: number(text).map(ConfigValue.number) ?? .string(text)
        }
    }

    // https://yaml.org/type/int.html and https://yaml.org/type/float.html
    private static func number(_ text: String) -> Double? {
        let sign: Double = text.hasPrefix("-") ? -1 : 1
        let unsigned = text.hasPrefix("-") || text.hasPrefix("+") ? String(text.dropFirst()) : text
        let digits = unsigned.replacing("_", with: "")
        func integer(_ digits: Substring, radix: Int) -> Double? {
            UInt64(digits, radix: radix).map { sign * Double($0) }
        }
        func sexagesimal() -> Double? {
            let parts = digits.split(separator: ":").map { Double($0) }
            guard parts.allSatisfy({ $0 != nil }) else { return nil }
            return sign * parts.reduce(0) { $0 * 60 + ($1 ?? 0) }
        }
        if unsigned.wholeMatch(of: /0b[01_]+/) != nil { return integer(digits.dropFirst(2), radix: 2) }
        if unsigned.wholeMatch(of: /0x[0-9a-fA-F_]+/) != nil { return integer(digits.dropFirst(2), radix: 16) }
        if unsigned.wholeMatch(of: /0[0-7_]+/) != nil { return integer(digits.dropFirst(), radix: 8) }
        if unsigned.wholeMatch(of: /0|[1-9][0-9_]*/) != nil { return integer(digits[...], radix: 10) }
        if unsigned.wholeMatch(of: /[1-9][0-9_]*(:[0-5]?[0-9])+/) != nil { return sexagesimal() }
        if unsigned.wholeMatch(of: /[0-9][0-9_]*\.[0-9_]*([eE][-+]?[0-9]+)?|\.[0-9_]+([eE][-+][0-9]+)?/) != nil {
            return Double(digits).map { sign * $0 }
        }
        if unsigned.wholeMatch(of: /[0-9][0-9_]*(:[0-5]?[0-9])+\.[0-9_]*/) != nil { return sexagesimal() }
        if unsigned.wholeMatch(of: /\.(inf|Inf|INF)/) != nil { return sign * .infinity }
        if text.wholeMatch(of: /\.(nan|NaN|NAN)/) != nil { return .nan }
        return nil
    }

    private func refuseAnchors(in lines: [Line], _ range: ClosedRange<Int>) throws {
        if let anchor = try firstAnchor(in: lines, range) {
            throw SyntaxError("this line defines an anchor, which other lines may use", at: anchor, in: bytes)
        }
    }

    // The first `&name` that starts a node in these lines, outside quotes, comments and block scalars.
    private func firstAnchor(in lines: [Line], _ range: ClosedRange<Int>) throws -> Int? {
        var index = range.lowerBound
        var blockScalarOwner: Int?
        while index <= range.upperBound {
            let line = lines[index]
            index += 1
            guard line.kind == .content else { continue }
            if let owner = blockScalarOwner, line.indentation > owner { continue }
            blockScalarOwner = nil
            let (position, owner, anchor) = valueStart(on: line)
            if let anchor { return anchor }
            guard position < line.end else { continue }
            switch bytes[position] {
            case .pipe, .greaterThan:
                blockScalarOwner = owner
            case .quote, .apostrophe:
                let end = try endOfQuoted(at: position)
                index = self.line(containing: end - 1, in: lines, from: index - 1) + 1
            case .openBracket, .openBrace:
                let (end, anchor) = try scanFlow(at: position)
                if let anchor { return anchor }
                index = self.line(containing: end - 1, in: lines, from: index - 1) + 1
            default:
                break
            }
        }
        return nil
    }

    // `owner` is the column of the item or key that holds the value.
    private func valueStart(on line: Line) -> (start: Int, owner: Int, anchor: Int?) {
        var position = line.first
        var owner = line.first - line.start
        while position < line.end, isListItem(at: position, line.end) {
            owner = position - line.start
            position = skipBlanks(from: position + 1, to: line.end)
        }
        if position < line.end, let found = try? key(at: position, end: line.end) {
            owner = position - line.start
            position = skipBlanks(from: found.colon + 1, to: line.end)
        }
        var anchor: Int?
        while position < line.end, bytes[position] == .ampersand || bytes[position] == .exclamation {
            if bytes[position] == .ampersand, anchor == nil { anchor = position }
            let token = bytes[position..<line.end].firstIndex(where: \.isBlank) ?? line.end
            position = skipBlanks(from: token, to: line.end)
        }
        return (position, owner, anchor)
    }

    private func blockScalar(on line: Line) -> BlockScalar? {
        let (position, owner, _) = valueStart(on: line)
        guard position < line.end, bytes[position] == .pipe || bytes[position] == .greaterThan else { return nil }
        let header = bytes[position..<line.end].prefix { !$0.isBlank }
        return BlockScalar(owner: owner, keepsBlankLines: header.contains(.plus))
    }

    // A comment after the key, or a comment line under it before the next content.
    private func holdsComments(_ member: Member, in lines: [Line]) -> Bool {
        if skipBlanks(from: member.colon + 1, to: lines[member.line].end) < lines[member.line].end { return true }
        for line in lines[(member.line + 1)...] {
            if line.kind == .content { return false }
            if line.kind == .comment, line.first - line.start > member.indentation { return true }
        }
        return false
    }

    // The step from a top-level key to the first line below it, else 2.
    private func indentationUnit(of root: Mapping, in lines: [Line]) -> Int {
        for member in root.members where member.inline.isEmpty {
            if let child = lines[(member.line + 1)..<(member.last + 1)].first(where: { $0.kind == .content }),
                child.indentation > member.indentation
            {
                return child.indentation - member.indentation
            }
        }
        return 2
    }

    // At the end of a text without a final newline, after one.
    private mutating func insert(_ text: String, at position: Int) {
        let prefix: [UInt8] = position == bytes.count && !bytes.isEmpty && bytes.last != .newline ? [.newline] : []
        bytes.insert(contentsOf: prefix + Array(text.utf8), at: position)
    }

    private func lines() -> [Line] {
        var lines: [Line] = []
        var start = bytes.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0
        while start < bytes.count {
            let end = bytes[start...].firstIndex(of: .newline) ?? bytes.count
            let indentation = bytes[start..<end].prefix { $0 == .space }.count
            let first = bytes[start..<end].firstIndex { $0 != .space && $0 != .tab } ?? end
            let kind: Line.Kind =
                bytes[first..<end].allSatisfy(\.isBlank) ? .blank : bytes[first] == .hash ? .comment : .content
            lines.append(Line(start: start, end: end, indentation: indentation, first: first, kind: kind))
            start = end + 1
        }
        return lines
    }

    private func next(_ line: Line) -> Int {
        min(line.end + 1, bytes.count)
    }

    private func line(containing offset: Int, in lines: [Line], from index: Int) -> Int {
        var index = index
        while index + 1 < lines.count, lines[index + 1].start <= offset { index += 1 }
        return index
    }

    private func isMarker(_ line: Line, _ marker: String) -> Bool {
        line.first == line.start && bytes[line.start..<line.end].starts(with: marker.utf8)
            && (line.start + 3 == line.end || bytes[line.start + 3].isBlank)
    }

    private func isListItem(at position: Int, _ end: Int) -> Bool {
        bytes[position] == .hyphen && (position + 1 == end || bytes[position + 1].isBlank)
    }

    // Whether a plain scalar can start here: not with an indicator, unless `-`, `?` or `:` comes before a non-blank.
    private func startsPlain(at position: Int, end: Int) -> Bool {
        let indicators: [UInt8] = [
            .comma, .openBracket, .closeBracket, .openBrace, .closeBrace, .hash, .ampersand, .asterisk, .exclamation,
            .pipe, .greaterThan, .apostrophe, .quote, .percent, .at, .backtick,
        ]
        let byte = bytes[position]
        if byte == .hyphen || byte == .question || byte == .colon {
            return position + 1 < end && !bytes[position + 1].isBlank
        }
        return !indicators.contains(byte)
    }

    private func endsLine(after offset: Int, _ line: Line) -> Bool {
        let rest = skipBlanks(from: offset, to: line.end)
        return rest == line.end || bytes[rest] == .hash
    }

    private func skipBlanks(from index: Int, to end: Int) -> Int {
        bytes[index..<end].firstIndex { !$0.isBlank } ?? end
    }

    private func spaces(_ count: Int) -> String {
        String(repeating: " ", count: count)
    }
}

extension UInt8 {
    fileprivate static let hyphen = UInt8(ascii: "-")
    fileprivate static let question = UInt8(ascii: "?")
    fileprivate static let ampersand = UInt8(ascii: "&")
    fileprivate static let exclamation = UInt8(ascii: "!")
    fileprivate static let pipe = UInt8(ascii: "|")
    fileprivate static let plus = UInt8(ascii: "+")
    fileprivate static let greaterThan = UInt8(ascii: ">")
    fileprivate static let percent = UInt8(ascii: "%")
    fileprivate static let at = UInt8(ascii: "@")
    fileprivate static let backtick = UInt8(ascii: "`")
}
