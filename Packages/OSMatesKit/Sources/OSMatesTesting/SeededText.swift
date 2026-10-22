// Printable ASCII text that a seed fixes, for tests that type it: SplitMix64 (Steele, Lea and Flood, 2014), one draw a
// character, and a draw that breaks a rule drawn again. The FX-35 probe measured Notepad with the texts of seeds 3501
// and 3502 (ADR-0066).
public enum SeededText {
    private static let alphabet = (0x20...0x7E).map { Character(UnicodeScalar(UInt8($0))) }

    // No leading "-" or space, which a command line would take for an option or drop; no trailing space; and no "n"
    // after a backslash, which `vm type` turns into Return.
    public static func printable(count: Int, seed: UInt64) -> String {
        var generator = SplitMix64(state: seed)
        var text: [Character] = []
        while text.count < count {
            let character = alphabet[Int(generator.next() % UInt64(alphabet.count))]
            if text.isEmpty, character == "-" || character == " " { continue }
            if text.count == count - 1, character == " " { continue }
            if text.last == "\\", character == "n" { continue }
            text.append(character)
        }
        return String(text)
    }

    struct SplitMix64 {
        var state: UInt64

        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }
}
