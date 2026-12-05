import Foundation

// Words quoted as a POSIX shell reads them.
public enum ShellWords {
    // A command for Terminal.
    public static func command(_ words: [String]) -> String {
        words.map { word($0, plain: "-_./@:=,") }.joined(separator: " ")
    }

    // A machine's name, host name or identifier as a command's argument: a name with a space is quoted (ADR-0235).
    public static func machine(_ reference: String) -> String {
        word(reference, plain: "-_.")
    }

    // As it is when it holds only ASCII letters, digits and `plain`, single-quoted otherwise.
    public static func word(_ text: String, plain: String) -> String {
        let isPlain = text.unicodeScalars.allSatisfy {
            $0.isASCII && (CharacterSet.alphanumerics.contains($0) || plain.unicodeScalars.contains($0))
        }
        return isPlain && !text.isEmpty ? text : quoted(text)
    }

    // Quotes are replaced by scalar: by Character, one a combining mark follows would stay and end the quoting.
    public static func quoted(_ text: String) -> String {
        "'" + String(text.unicodeScalars.replacing("'".unicodeScalars, with: #"'\''"#.unicodeScalars)) + "'"
    }
}
