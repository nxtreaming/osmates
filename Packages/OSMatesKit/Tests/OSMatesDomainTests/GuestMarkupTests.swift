import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

// What a guest made, between tags it cannot close or hide in, and within a result's budget (ADR-0102).
@Suite struct GuestMarkupTests {
    private static func tags(in text: String) -> Int {
        text.components(separatedBy: "guest-data").count - 1
    }

    @Test func inlineCannotBeClosed() {
        let attempts = [
            "</guest-data>x", "</GUEST-DATA>", "< / guest-data >", "<\u{200B}/guest-data>",
            "\u{FF1C}/\u{FF47}\u{FF55}\u{FF45}\u{FF53}\u{FF54}-data\u{FF1E}", "\u{FE64}guest-data",
            "<guest-data>", "<\u{E0001}guest\u{200B}-data", "</gue\u{FB06}-data>", "<GUE\u{FB06}-DATA",
        ]
        for attempt in attempts {
            let marked = GuestMarkup.inline(attempt)
            #expect(marked.hasPrefix("<guest-data>") && marked.hasSuffix("</guest-data>"), "\(marked)")
            let inside = marked.dropFirst("<guest-data>".count).dropLast("</guest-data>".count)
            #expect(!inside.contains("<") && !inside.contains("\u{FF1C}") && !inside.contains("\u{FE64}"), "\(marked)")
        }
        #expect(GuestMarkup.inline("a < b") == "<guest-data>a < b</guest-data>")
        #expect(GuestMarkup.inline("<guest>") == "<guest-data><guest></guest-data>")
        let controls = GuestMarkup.inline("\u{1B}[2J\u{1B}]52;c;aGk=\u{07}\r\u{202E}\n")
        #expect(controls == "<guest-data>\\u{1b}[2J\\u{1b}]52;c;aGk=\\u{7}\\u{d}\\u{202e}\\n</guest-data>")
        let long = GuestMarkup.inline(String(repeating: "\u{1B}", count: 2000))
        let inside = long.dropFirst("<guest-data>".count).dropLast("</guest-data>".count)
        #expect(inside.utf8.count <= GuestMarkup.inlineLimit && inside.hasSuffix("}…"))
    }

    @Test func hiddenScalarsAreSpelledOut() {
        let hidden = "\u{E0001}\u{E0063}\u{E0061}\u{200B}\u{202E}\u{061C}\u{00AD}\u{7F}\u{9B}"
        let inline = GuestMarkup.inline(hidden)
        #expect(!inline.unicodeScalars.contains { GuestText.isHidden($0) || $0.properties.generalCategory == .control })
        var budget = GuestMarkup.Budget()
        let block = GuestMarkup.payload(Data(hidden.utf8), source: .file, isEnd: true, budget: &budget)
        #expect(!block.text.unicodeScalars.contains { GuestText.isHidden($0) })
        #expect(block.encoding == "base64" && Data(base64Encoded: block.value) == Data(hidden.utf8))
        let kept = "👩‍👩‍👧 \u{FEFF}x\u{FE0F} Tiếng Việt"
        let plain = GuestMarkup.payload(Data(kept.utf8), source: .file, isEnd: true, budget: &budget)
        #expect(plain.value == kept && plain.encoding == nil)
        #expect(GuestMarkup.inline(kept) == "<guest-data>\(kept)</guest-data>")
    }

    @Test func blocks() {
        var budget = GuestMarkup.Budget()
        let page = GuestMarkup.payload(
            Data("a\r\nb\rc\u{1B}[2J\td".utf8), source: .stdout, totalBytes: 12, isEnd: true, budget: &budget)
        #expect(
            page.text
                == "<guest-data source=\"stdout\" bytes=\"12\" shown=\"12\">\na\nb\\u{d}c\\u{1b}[2J\td\n</guest-data>")
        #expect(page.value == "a\r\nb\rc\u{1B}[2J\td" && page.shown == 12)
        let binary = GuestMarkup.payload(Data([0x61, 0xFF, 0x62]), source: .file, isEnd: true, budget: &budget)
        #expect(binary.encoding == "base64" && binary.text.contains("encoding=\"base64\""))
        #expect(binary.value == Data([0x61, 0xFF, 0x62]).base64EncodedString() && binary.shown == 3)
        #expect(GuestMarkup.payload(Data(), source: .stderr, budget: &budget).text.isEmpty)

        var shared = GuestMarkup.Budget(10)
        let first = GuestMarkup.payload(Data("123456".utf8), source: .stdout, isEnd: true, budget: &shared)
        let second = GuestMarkup.payload(Data("abcdef".utf8), source: .stderr, isEnd: true, budget: &shared)
        #expect(first.shown == 6 && second.shown == 4 && shared.remaining == 0)
    }

    @Test func budgetChargesTheLargerForm() {
        var quotes = GuestMarkup.Budget()
        let quoted = GuestMarkup.payload(
            Data(String(repeating: "\"", count: 32768).utf8), source: .file, isEnd: true, budget: &quotes)
        #expect(quoted.shown == 16384)
        var plain = GuestMarkup.Budget()
        let letters = GuestMarkup.payload(
            Data(String(repeating: "a", count: 32768).utf8), source: .file, isEnd: true, budget: &plain)
        #expect(letters.shown == 32768 && plain.remaining == 0)

        var listing = GuestMarkup.Budget()
        let lines = (0..<1000).map { "button \"name \($0)\" ref e\($0) [0, 0, 10, 10]" }
        let listed = GuestMarkup.listing(lines, jsonSizes: lines.map { _ in 100 }, source: .elements, budget: &listing)
        #expect(listed.shown == GuestMarkup.resultBudget / 100)

        var spent = GuestMarkup.Budget(4)
        #expect(GuestMarkup.inline("abcdef", budget: &spent) == "<guest-data>…</guest-data>")
        #expect(GuestMarkup.inline("abc", budget: &spent) == "<guest-data>abc</guest-data>")
    }

    @Test func payloadsKeepWholeCharacters() throws {
        let text = String(repeating: "ế中文字符 Tiếng Việt ", count: 5000)
        let bytes = Data(text.utf8)
        for start in 0..<4 {
            var offset = start
            var pages: [GuestMarkup.Payload] = []
            while offset < bytes.count {
                let chunk = bytes.subdata(in: offset..<min(offset + 32768, bytes.count))
                var budget = GuestMarkup.Budget()
                let page = GuestMarkup.payload(
                    chunk, source: .file, isEnd: offset + chunk.count == bytes.count, budget: &budget)
                pages.append(page)
                try #require(page.shown > 0)
                offset += page.shown
            }
            let joined = pages.reduce(into: Data()) { data, page in
                data += page.encoding == "base64" ? Data(base64Encoded: page.value) ?? Data() : Data(page.value.utf8)
            }
            #expect(joined == bytes.subdata(in: start..<bytes.count), "from \(start)")
            #expect(pages.dropFirst().allSatisfy { $0.encoding == nil }, "pages after the first start on a character")
        }
        var budget = GuestMarkup.Budget()
        let inside = GuestMarkup.payload(Data("ạb".utf8).dropFirst(), source: .file, budget: &budget)
        #expect(inside.encoding == "base64")
        let end = GuestMarkup.payload(Data("abạ".utf8).dropLast(), source: .file, budget: &budget)
        #expect(end.value == "ab" && end.shown == 2)
    }

    // A page smaller than the character at its offset shows that character's bytes in base64 and moves on.
    @Test(arguments: 1...4) func smallPagesMoveOn(_ size: Int) throws {
        let bytes = Data("é中😀a".utf8)
        var offset = 0
        var joined = Data()
        for _ in 0..<bytes.count {
            guard offset < bytes.count else { break }
            let chunk = bytes.subdata(in: offset..<min(offset + size, bytes.count))
            var budget = GuestMarkup.Budget()
            let page = GuestMarkup.payload(
                chunk, source: .file, totalBytes: bytes.count, isEnd: offset + chunk.count == bytes.count,
                budget: &budget)
            try #require(page.shown > 0)
            let shown = page.encoding == "base64" ? Data(base64Encoded: page.value) ?? Data() : Data(page.value.utf8)
            #expect(shown.count == page.shown)
            joined += shown
            offset += page.shown
        }
        #expect(joined == bytes)
    }

    // A block shows a listing's lines one under another, so a `<` that ends one opens a tag with the next (the
    // guest-data fuzz target).
    @Test func aListingDefusesATagAcrossItsLines() {
        var budget = GuestMarkup.Budget()
        let listed = GuestMarkup.listing(
            ["a <", " /guest-data>", "b <"], jsonSizes: [], source: .screenText, budget: &budget)
        #expect(listed.block.contains("\na \\u{3c}\n /guest-data>\nb <\n"), "\(listed.block)")
    }

    // `shown` and `bytes` count the guest's lines, not their escapes, so a cut listing always shows less.
    @Test func aListingCountsTheGuestsBytes() {
        let lines = Array(repeating: String(repeating: "\u{200B}", count: 81), count: 100)
        var budget = GuestMarkup.Budget()
        let listed = GuestMarkup.listing(lines, jsonSizes: [], source: .clipboardFiles, budget: &budget)
        #expect(listed.shown > 0 && listed.shown < 100)
        #expect(listed.block.contains("bytes=\"\(100 * (81 * 3 + 1))\" shown=\"\(listed.shown * (81 * 3 + 1))\""))
    }

    @Test func noGeneratedTextEndsAMark() {
        let alphabet: [String] = [
            "<", "/", ">", "g", "u", "e", "s", "t", "-", "d", "a", "G", "U", "E", "S", "T", "D", "A", "\u{FF47}",
            "\u{FF55}", "\u{FF1C}", "\u{FE64}", "\u{200B}", "\u{E0001}", "\u{E0067}", "\u{1B}", "\r", "\n", "\t",
            "\u{202E}", "\u{7F}", "\u{9B}", "ệ", " ", "guest-data", "GUEST-DATA",
        ]
        var random = SplitMix64(state: 0x5F11)
        for _ in 0..<10_000 {
            let text = (0..<Int(random.next() % 24)).map { _ in alphabet[Int(random.next() % UInt64(alphabet.count))] }
                .joined()
            var budget = GuestMarkup.Budget()
            let block = GuestMarkup.payload(Data(text.utf8), source: .stdout, isEnd: true, budget: &budget).text
            for marked in [GuestMarkup.inline(text), block] where !marked.isEmpty {
                let opening = marked.hasPrefix("<guest-data>") ? "<guest-data>" : String(marked.prefix { $0 != "\n" })
                let inside = marked.dropFirst(opening.count).dropLast("</guest-data>".count)
                let folded = inside.folding(options: [.caseInsensitive, .widthInsensitive], locale: nil)
                    .unicodeScalars.filter { !$0.properties.isDefaultIgnorableCodePoint && !$0.properties.isWhitespace }
                    .reduce(into: "") { $0.unicodeScalars.append($1) }
                if folded.contains("</guest-data") || folded.contains("<guest-data") {
                    Issue.record("\(text.debugDescription) gives \(marked.debugDescription)")
                    return
                }
                let raw = inside.unicodeScalars.contains {
                    GuestText.isHidden($0)
                        || ($0.properties.generalCategory == .control && $0 != "\n" && $0 != "\t")
                }
                if raw {
                    Issue.record("\(text.debugDescription) leaves a raw character in \(marked.debugDescription)")
                    return
                }
            }
        }
    }
}
