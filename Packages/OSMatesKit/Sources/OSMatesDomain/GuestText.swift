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

    // The bidi controls that can reorder what a terminal or a client shows, as in a file name that hides its extension.
    static func isBidiControl(_ scalar: Unicode.Scalar) -> Bool {
        [0x061C, 0x200E, 0x200F].contains(scalar.value) || (0x202A...0x202E).contains(scalar.value)
            || (0x2066...0x2069).contains(scalar.value)
    }

    // Guest text reaches terminals and models: control and bidi characters are written as \n, \t or \u{...}, so a
    // name cannot clear a screen, set a clipboard through OSC 52 or reorder the line around it.
    public static func escaped(_ text: String) -> String {
        var result = ""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\n": result += "\\n"
            case "\t": result += "\\t"
            case _ where isControl(scalar) || isBidiControl(scalar):
                result += "\\u{" + String(scalar.value, radix: 16) + "}"
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result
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

    // JSON in which DEL, C1 and the bidi controls are \u escapes too, as JSONEncoder writes only C0 that way. They occur
    // only inside strings, so the JSON decodes to the same values.
    public static func escapedJSON(_ json: Data) -> Data {
        let escapes = { (scalar: Unicode.Scalar) in (0x7F...0x9F).contains(scalar.value) || isBidiControl(scalar) }
        let text = String(decoding: json, as: UTF8.self)
        guard text.unicodeScalars.contains(where: escapes) else { return json }
        var result = ""
        for scalar in text.unicodeScalars {
            if escapes(scalar) {
                result += String(format: "\\u%04x", scalar.value)
            } else {
                result.unicodeScalars.append(scalar)
            }
        }
        return Data(result.utf8)
    }
}
