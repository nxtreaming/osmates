import Foundation
import Testing

@testable import OSMatesDomain

// The newest lines of a console or a log that diagnostics keep (ADR-0103 point 9).
@Suite struct DiagnosticsTextTests {
    @Test func keepsWholeCharactersAtTheCut() {
        let (text, cut) = DiagnosticsText.newest(String(repeating: "é", count: 10), limit: 5)
        #expect(cut)
        #expect(text == "éé")
        #expect(!text.unicodeScalars.contains("\u{FFFD}"))
        #expect(text.utf8.count <= 5)
    }

    @Test func cutsAtALineStart() {
        let (text, cut) = DiagnosticsText.newest("first line\nsecond\nthird", limit: 14)
        #expect(cut)
        #expect(text == "second\nthird")
        #expect(DiagnosticsText.newest("short", limit: 14) == ("short", false))
    }
}
