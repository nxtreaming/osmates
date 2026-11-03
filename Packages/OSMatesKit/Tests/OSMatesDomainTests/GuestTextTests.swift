import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

// Guest text as the host prints it.
@Suite struct GuestTextTests {
    @Test func printableTextHasNoControlCharacters() {
        #expect(GuestText.printable("a\u{1B}[2Jb\nc") == "a [2Jb c")
        #expect(GuestText.printable(String(repeating: "ạ", count: 400)).utf8.count <= GuestText.maximumLength)
    }

    @Test func escapesControlAndBidiCharacters() {
        #expect(GuestText.escaped("a\u{1B}[2J") == "a\\u{1b}[2J")
        #expect(GuestText.escaped("\u{1B}]52;c;aGk=\u{07}") == "\\u{1b}]52;c;aGk=\\u{7}")
        #expect(GuestText.escaped("x\u{9B}y\u{7F}") == "x\\u{9b}y\\u{7f}")
        #expect(GuestText.escaped("invoice\u{202E}fdp.exe") == "invoice\\u{202e}fdp.exe")
        #expect(GuestText.escaped("line\nnext\ttab") == "line\\nnext\\ttab")
        #expect(GuestText.escaped("Xin chào Việt Nam, 你好 😀") == "Xin chào Việt Nam, 你好 😀")
        #expect(GuestText.escaped("C:\\Users\\dat") == "C:\\Users\\dat")
        #expect(GuestText.hasControlCharacters("a\u{85}"))
        #expect(!GuestText.hasControlCharacters("Xin chào"))
    }

    @Test func quotesAShortEscapedPrefix() {
        #expect(GuestText.quoted("widget") == "\"widget\"")
        #expect(GuestText.quoted("a\u{202E}b\u{1B}c") == "\"a\\u{202e}b\\u{1b}c\"")
        let long = GuestText.quoted(String(repeating: "x", count: 1 << 20))
        #expect(long == "\"" + String(repeating: "x", count: GuestText.maximumQuoted) + "…\"")
        #expect(GuestText.quoted(String(repeating: "x", count: GuestText.maximumQuoted)).count == 66)
        #expect(GuestText.quoted("e" + String(repeating: "\u{301}", count: 1000)).unicodeScalars.count == 67)
    }

    @Test func capsAReasonAt200Characters() {
        #expect(GuestText.capped("refused") == "refused")
        let long = GuestText.capped(String(repeating: "x", count: 500))
        #expect(long.count == GuestText.maximumReason && long.hasSuffix("x…"))
        #expect(GuestText.capped(String(repeating: "x", count: GuestText.maximumReason)).count == 200)
    }

    // printJSON writes them as \u escapes, which decode to the same text.
    @Test func escapedJSONStillDecodes() throws {
        let names = ["a\u{9B}b", "invoice\u{202E}fdp.exe", "d\u{7F}", "Xin chào\nnext", "\u{2066}x\u{2069}"]
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let json = GuestText.escapedJSON(try encoder.encode(["names": names]))
        let text = String(decoding: json, as: UTF8.self)
        #expect(text.contains("\\u009b") && text.contains("\\u202e") && text.contains("\\u007f"))
        #expect(!text.unicodeScalars.contains { (0x7F...0x9F).contains($0.value) || $0.value == 0x202E })
        #expect(try JSONDecoder().decode([String: [String]].self, from: json) == ["names": names])
        let plain = try encoder.encode(["name": "OK"])
        #expect(GuestText.escapedJSON(plain) == plain)
    }

    // A line splitter sees one line per value: U+2028 and U+2029 are \u escapes too (ADR-0130).
    @Test func escapesLineSeparators() throws {
        let json = GuestText.escapedJSON(try JSONEncoder().encode(["name": HostileGuest.lineBreaking]))
        let text = String(decoding: json, as: UTF8.self)
        #expect(text.contains("\\u2028") && text.contains("\\u2029"))
        #expect(!text.unicodeScalars.contains { $0.value == 0x2028 || $0.value == 0x2029 })
        #expect(text.split(whereSeparator: \.isNewline).count == 1)
        #expect(try JSONDecoder().decode([String: String].self, from: json) == ["name": HostileGuest.lineBreaking])
    }

    // A block keeps its lines: LF and tab stay, CR LF is LF, a lone CR is spelled out (ADR-0102).
    @Test func escapesABlockLineByLine() {
        #expect(GuestText.escapedBlock("a\r\nb\rc\u{1B}[2J\td\n") == "a\nb\\u{d}c\\u{1b}[2J\td\n")
        #expect(GuestText.escapedBlock("x\u{E0063}\u{200B}y") == "x\\u{e0063}\\u{200b}y")
    }

    @Test func cutsBetweenCharactersAndOutsideEscapes() {
        #expect(GuestText.cut("abcdef", maximumBytes: 3) == ("abc", true))
        #expect(GuestText.cut("abc", maximumBytes: 3) == ("abc", false))
        #expect(GuestText.cut("ab\\u{1b}cd", maximumBytes: 5) == ("ab", true))
        #expect(GuestText.cut("ab\\u{1b}cd", maximumBytes: 8) == ("ab\\u{1b}", true))
        #expect(GuestText.cut("ạạạ", maximumBytes: 7) == ("ạạ", true))
        #expect(GuestText.cut("👩‍👩‍👧x", maximumBytes: 10) == ("", true))
        let inline = GuestText.inlineEscaped(String(repeating: "\u{1B}", count: 2000))
        #expect(inline.utf8.count <= GuestText.maximumLength && inline.hasSuffix("}…"))
        #expect(GuestText.cut("\\u{" + String(repeating: "0", count: 7) + "}x", maximumBytes: 4) == ("\\u{0", true))
        #expect(GuestText.cut("\\u{\u{FF11}}x", maximumBytes: 4) == ("\\u{", true), "a fullwidth 1 is no escape")
    }

    // A combining mark joins an escape's brace, and an Arabic number sign its backslash, in one character; the cut keeps
    // both whole (the guest-data fuzz target).
    @Test func cutsEscapesWholeBesideJoiningCharacters() {
        #expect(GuestText.cut("\\u{1b}\u{301}\\u{1b}", maximumBytes: 10) == ("\\u{1b}\u{301}", true))
        #expect(GuestText.cut("\u{600}\\u{1b}x", maximumBytes: 5) == ("", true))
        #expect(GuestText.cut("\u{600}\\u{1b}x", maximumBytes: 8) == ("\u{600}\\u{1b}", true))
    }

    // An escape's brace is looked for within six digits, so text of unclosed escapes is cut in one pass.
    @Test func cutsUnclosedEscapesInLinearTime() {
        let text = String(repeating: "\\u{", count: 300_000) + "}"
        let started = ContinuousClock.now
        #expect(GuestText.cut(text, maximumBytes: 1024) == (String(text.prefix(1024)), true))
        #expect(ContinuousClock.now - started < .seconds(5))
    }

    // Bidi controls, tag characters and other default-ignorable code points but those scripts and emoji need.
    @Test func hiddenIsTheDefaultIgnorableSetButFive() {
        let kept: Set<UInt32> = [0x200C, 0x200D, 0xFEFF]
        for value in UInt32(0)...0x10FFFF {
            guard let scalar = Unicode.Scalar(value) else { continue }
            let properties = scalar.properties
            // Unicode's Variation_Selector: Mongolian's free ones and the two blocks.
            let variation =
                (0x180B...0x180D).contains(value) || value == 0x180F || (0xFE00...0xFE0F).contains(value)
                || (0xE0100...0xE01EF).contains(value)
            let expected =
                properties.isBidiControl || (0xE0000...0xE007F).contains(value)
                || (properties.isDefaultIgnorableCodePoint && !kept.contains(value) && !variation)
            if GuestText.isHidden(scalar) != expected {
                Issue.record("U+\(String(value, radix: 16))")
                return
            }
        }
        for hidden: Unicode.Scalar in ["\u{E0001}", "\u{E0063}", "\u{200B}", "\u{202E}", "\u{061C}", "\u{00AD}"] {
            #expect(GuestText.escaped(String(hidden)) == "\\u{" + String(hidden.value, radix: 16) + "}")
        }
        #expect(GuestText.escaped("👩‍👩‍👧 \u{FEFF}x\u{FE0F}") == "👩‍👩‍👧 \u{FEFF}x\u{FE0F}")
        #expect(GuestText.escaped("ᠠ\u{180B}ᠡ\u{180F}") == "ᠠ\u{180B}ᠡ\u{180F}")
    }

    @Test func escapedJSONWritesSurrogatePairs() throws {
        let json = GuestText.escapedJSON(try JSONEncoder().encode(["tag": "a\u{E0063}b"]))
        let text = String(decoding: json, as: UTF8.self)
        #expect(text.contains("\\udb40\\udc63"), "\(text)")
        #expect(try JSONDecoder().decode([String: String].self, from: json) == ["tag": "a\u{E0063}b"])
    }
}
