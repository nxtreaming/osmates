import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

// The scan finds what a client would hand its model unmarked or raw, so a surface that stops escaping fails the hostile
// scans (ADR-0102).
@Suite struct GuestMarkupScanTests {
    static func result(text: String = "Done.", structured: Any) -> [String: Any] {
        ["content": [["type": "text", "text": text]], "structuredContent": structured]
    }

    @Test func aMarkedResultPasses() {
        let structured: [String: Any] = [
            "name": ["guest_data": "osmcanary \\u{1b}"],
            "file": ["guest_data": "osmcanary\u{1B}[2J\n", "bytes": 12, "shown": 12],
            "lines": ["guest_data": [["text": "osmcanary \\u{202e}", "box": [0, 0, 1, 1]]]],
            "error": "The agent said <guest-data>osmcanary</guest-data>.",
        ]
        let text =
            "Host name <guest-data>osmcanary</guest-data>.\n"
            + GuestMarkup.block("osmcanary", source: .file, bytes: 9, shown: 9, encoding: nil)
        #expect(GuestMarkupScan.problems(inResult: Self.result(text: text, structured: structured)).isEmpty)
    }

    static var flawed: [String: [String: Any]] {
        [
            "a listing with a raw bidi control": ["lines": ["guest_data": [["text": "a\u{202E}b"]]]],
            "a listing with a raw ESC": ["lines": ["guest_data": [["text": "a\u{1B}[2J"]]]],
            "a value with a raw ESC": ["name": ["guest_data": "a\u{1B}[2J"]],
            "a value with a raw tag character": ["name": ["guest_data": "a\u{E0063}"]],
            "a payload with a hidden character": ["file": ["guest_data": "a\u{200B}", "bytes": 4, "shown": 4]],
            "the canary unmarked": ["error": "The agent said osmcanary."],
            "a raw ESC in OSMates' words": ["error": "The agent said \u{1B}[2J."],
        ]
    }

    @Test(arguments: flawed.keys.sorted())
    func findsWhatIsRawOrUnmarked(_ flaw: String) throws {
        let structured = try #require(Self.flawed[flaw])
        #expect(!GuestMarkupScan.problems(inResult: Self.result(structured: structured)).isEmpty, "\(flaw)")
    }

    // A model reads scalars: a combining mark after `>`, or a prefix before `<`, leaves the tag a tag.
    @Test func readsMarksThatJoinTheGuestsCharacters() {
        let text = "Host name <guest-data>\u{301}osmcanary\u{600}</guest-data>."
        #expect(GuestMarkupScan.problems(inResult: Self.result(text: text, structured: ["error": text])).isEmpty)
    }

    // An ellipsis stands for what the budget left out, in OSMates' words.
    @Test func anEllipsisIsNotTheGuestsText() {
        let file = String(repeating: "a", count: GuestMarkup.resultBudget)
        let text =
            GuestMarkup.block(file, source: .file, bytes: 40_000, shown: file.utf8.count, encoding: nil)
            + "\nThe agent says <guest-data>…</guest-data>."
        let structured: [String: Any] = [
            "file": ["guest_data": file, "bytes": 40_000, "shown": file.utf8.count], "name": ["guest_data": "…"],
        ]
        #expect(GuestMarkupScan.problems(inResult: Self.result(text: text, structured: structured)).isEmpty)
    }

    @Test func findsTextOutsideItsMarks() {
        for text in [
            "Host name osmcanary.", "A \u{202E} hides.", "<guest-data>a</guest-data></guest-data>",
            "<guest-data source=\"file\" bytes=\"1\" shown=\"1\">\na</guest-data>",
        ] {
            #expect(!GuestMarkupScan.problems(inResult: Self.result(text: text, structured: [:])).isEmpty, "\(text)")
        }
    }
}
