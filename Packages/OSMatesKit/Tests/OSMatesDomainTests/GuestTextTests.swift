import Foundation
import OSMatesDomain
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
}
