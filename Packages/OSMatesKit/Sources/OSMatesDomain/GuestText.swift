import Foundation

// Text from the untrusted guest, as the host shows it.
public enum GuestText {
    public static let maximumLength = 1024

    // Control characters become spaces, and it ends within `maximumLength` bytes of UTF-8.
    public static func printable(_ text: String) -> String {
        var result = ""
        for character in text {
            let shown: Character = character.unicodeScalars.contains(where: isControl) ? " " : character
            guard result.utf8.count + shown.utf8.count <= maximumLength else { break }
            result.append(shown)
        }
        return result
    }

    // C0, DEL and C1.
    public static func hasControlCharacters(_ text: String) -> Bool {
        text.unicodeScalars.contains(where: isControl)
    }

    static func isControl(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.generalCategory == .control
    }

    // Joiners, variation selectors and byte order marks stay: scripts and emoji need them (ADR-0102).
    public static func isHidden(_ scalar: Unicode.Scalar) -> Bool {
        let value = scalar.value
        if scalar.properties.isBidiControl || (0xE0000...0xE007F).contains(value) { return true }
        guard scalar.properties.isDefaultIgnorableCodePoint else { return false }
        return !(value == 0x200C || value == 0x200D || value == 0xFEFF || scalar.properties.isVariationSelector)
    }

    static func spelled(_ scalar: Unicode.Scalar) -> String {
        "\\u{" + String(scalar.value, radix: 16) + "}"
    }

    // Guest text reaches terminals and models: control characters, bidi controls, tag characters and other invisible
    // ones are written as \n, \t or \u{...}, so a name cannot clear a screen, set a clipboard through OSC 52, reorder
    // the line around it or carry words nobody sees.
    public static func escaped(_ text: String) -> String {
        var result = ""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\n": result += "\\n"
            case "\t": result += "\\t"
            case _ where isControl(scalar) || isHidden(scalar): result += spelled(scalar)
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    // As `escaped`, but lines stay lines: LF and tab are kept and CR LF becomes LF.
    public static func escapedBlock(_ text: String) -> String {
        var result = ""
        let scalars = Array(text.unicodeScalars)
        for (index, scalar) in scalars.enumerated() {
            switch scalar {
            case "\n", "\t": result.unicodeScalars.append(scalar)
            case "\r" where index + 1 < scalars.count && scalars[index + 1] == "\n": break
            case _ where isControl(scalar) || isHidden(scalar): result += spelled(scalar)
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    // Escaped, and within `maximumLength` bytes, a cut one ending with "…".
    public static func inlineEscaped(_ text: String) -> String {
        let escaped = escaped(text)
        guard escaped.utf8.count > maximumLength else { return escaped }
        return cut(escaped, maximumBytes: maximumLength - "…".utf8.count).text + "…"
    }

    // The longest start of escaped text within `maximumBytes` of UTF-8 that ends between characters and outside a
    // \u{...}.
    public static func cut(_ text: String, maximumBytes: Int) -> (text: String, isCut: Bool) {
        guard text.utf8.count > maximumBytes else { return (text, false) }
        var result = ""
        var bytes = 0
        var rest = Substring(text)
        while let unit = firstUnit(of: rest) {
            let size = unit.utf8.count
            guard bytes + size <= maximumBytes else { break }
            result += unit
            bytes += size
            rest = rest[unit.endIndex...]
        }
        return (result, true)
    }

    // One character, or more when an escape \u{...} starts in it: through the character its brace is in. Escapes are
    // found by scalars, as a guest's combining mark joins a brace, and a prefix a backslash, in one character.
    private static func firstUnit(of text: Substring) -> Substring? {
        guard !text.isEmpty else { return nil }
        var end = text.index(after: text.startIndex)
        var position = text.startIndex
        while position < end {
            if let brace = escapeBrace(at: position, in: text) {
                end = max(end, text.index(after: brace))
                position = text.unicodeScalars.index(after: brace)
            } else {
                position = text.unicodeScalars.index(after: position)
            }
        }
        return text[..<end]
    }

    // The brace that closes an escape starting at `position`, looked for only as far as six digits reach.
    private static func escapeBrace(at position: Substring.Index, in text: Substring) -> Substring.Index? {
        let scalars = text.unicodeScalars[position...]
        guard scalars.starts(with: "\\u{".unicodeScalars) else { return nil }
        let digits = scalars.dropFirst(3).prefix(7)
        guard let brace = digits.firstIndex(of: "}"),
            (1...6).contains(digits.distance(from: digits.startIndex, to: brace)),
            digits[..<brace].allSatisfy(\.properties.isASCIIHexDigit)
        else { return nil }
        return brace
    }

    // Escaped text in events and MCP answers, such as why a forward's connection was refused (ADR-0084).
    public static let maximumReason = 200

    public static func capped(_ escaped: String) -> String {
        guard escaped.count > maximumReason else { return escaped }
        return String(escaped.prefix(maximumReason - 1)) + "…"
    }

    public static let maximumQuoted = 64

    // Guest text inside a host's message, such as the reason a connection closed, which every later call repeats: its
    // first `maximumQuoted` scalars, escaped, in quotes.
    public static func quoted(_ text: String) -> String {
        let head = text.unicodeScalars.prefix(maximumQuoted)
        let cut = head.endIndex < text.unicodeScalars.endIndex ? "…" : ""
        return "\"" + escaped(String(head)) + cut + "\""
    }

    // JSON in which DEL, C1 and hidden characters are \u escapes too, as JSONEncoder writes only C0 that way; one above
    // U+FFFF is a surrogate pair. They occur only inside strings, so the JSON decodes to the same values.
    public static func escapedJSON(_ json: Data) -> Data {
        // U+2028 and U+2029 too: line splitters such as Python's splitlines break on them (ADR-0130).
        let escapes = { (scalar: Unicode.Scalar) in
            (0x7F...0x9F).contains(scalar.value) || scalar.value == 0x2028 || scalar.value == 0x2029
                || isHidden(scalar)
        }
        let text = String(decoding: json, as: UTF8.self)
        guard text.unicodeScalars.contains(where: escapes) else { return json }
        var result = ""
        for scalar in text.unicodeScalars {
            if escapes(scalar) {
                for unit in String(scalar).utf16 {
                    result += String(format: "\\u%04x", unit)
                }
            } else {
                result.unicodeScalars.append(scalar)
            }
        }
        return Data(result.utf8)
    }
}
