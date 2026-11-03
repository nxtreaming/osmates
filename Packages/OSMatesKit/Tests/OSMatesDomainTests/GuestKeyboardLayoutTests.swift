import Foundation
import OSMatesTesting
import Testing

@testable import OSMatesDomain

@Suite struct GuestKeyboardLayoutTests {
    let french = GuestKeyboardLayoutSamples.french
    let international = GuestKeyboardLayoutSamples.usInternational
    let altGr: [Key] = [.control, .rightOption]

    @Test func typesOnFrenchKeys() throws {
        #expect(try french.runs(typing: "aqzwm") == [KeystrokeRun(keys: [.q, .a, .w, .z, .semicolon])])
        #expect(try french.runs(typing: "AZ") == [KeystrokeRun(modifiers: [.shift], keys: [.q, .w])])
        #expect(try french.runs(typing: "@") == [KeystrokeRun(modifiers: altGr, keys: [.digit0])])
        #expect(try french.runs(typing: "1") == [KeystrokeRun(modifiers: [.shift], keys: [.digit1])])
        #expect(try french.runs(typing: "é") == [KeystrokeRun(keys: [.digit2])])
        // A combining acute after e is é once normalized.
        #expect(try french.runs(typing: "e\u{301}") == [KeystrokeRun(keys: [.digit2])])
    }

    // A printable ASCII character a dead key shows is the dead key, alone in its run, then Space.
    @Test func typesADeadKeyThenSpace() throws {
        #expect(
            try french.runs(typing: "~a") == [
                KeystrokeRun(modifiers: altGr, keys: [.digit2]), KeystrokeRun(keys: [.space, .q]),
            ])
        #expect(
            try international.runs(typing: "'") == [KeystrokeRun(keys: [.quote]), KeystrokeRun(keys: [.space])])
        #expect(try international.runs(typing: "é") == [KeystrokeRun(modifiers: altGr, keys: [.e])])
        // Return and Tab are their own keys.
        #expect(try french.runs(typing: "a\n\tb") == [KeystrokeRun(keys: [.q, .return, .tab, .b])])
    }

    // Letters that need a dead key and a base are refused whole, with nothing typed, and so is any other character
    // only a dead key shows: a layout may compose it with Space into another.
    @Test func refusesWhatNeedsAComposition() {
        #expect(throws: TypingRefusal.character("ê", layout: .windows("040C040C"))) { try french.runs(typing: "aê") }
        #expect(throws: TypingRefusal.character("¨", layout: .windows("040C040C"))) { try french.runs(typing: "a¨") }
        #expect(throws: TypingRefusal.character("ß", layout: .windows("040C040C"))) { try french.runs(typing: "ß") }
    }

    @Test func dropsEntriesItCannotUse() throws {
        typealias Entry = GuestKeyboardLayout.Entry
        let space = Entry(scan: 0x39, vk: 0x20, text: " ")
        let layout = try #require(
            GuestKeyboardLayout(
                layout: "04090409",
                keys: [
                    space, Entry(scan: 0x01, vk: 0x1B, text: "a"), Entry(scan: 0x1C, vk: 0x0D, text: "b"),
                    Entry(scan: 0x3B, vk: 0x70, text: "c"), Entry(scan: 0x1E, vk: 0, text: "d"),
                    Entry(scan: 0x1F, vk: 0x53, text: "ss"), Entry(scan: 0x20, vk: 0x44, text: "\u{7}"),
                    Entry(scan: 0x21, vk: 0x46, text: "f"),
                ]))
        #expect(layout.keys == [space, Entry(scan: 0x21, vk: 0x46, text: "f")])
        #expect(GuestKeyboardLayout(layout: "0409", keys: [space]) == nil)
        #expect(GuestKeyboardLayout(layout: "0409040\u{FF19}", keys: [space]) == nil, "a fullwidth 9")
        #expect(GuestKeyboardLayout(layout: "04090\u{FF19}", keys: [space]) == nil, "a fullwidth 9 in 8 bytes")
        #expect(
            GuestKeyboardLayout(layout: "040C040C", keys: [Entry(scan: 0x39, vk: 0x20, text: "^", dead: true)]) == nil)
    }

    @Test func findsTheKeyOfAVirtualKey() {
        #expect(french.key(forVirtualKey: 0x41) == .q)
        #expect(french.key(forVirtualKey: 0x51) == .a)
        #expect(GuestKeyboardLayoutSamples.us.key(forVirtualKey: 0x41) == .a)
        #expect(GuestKeyboardLayout.virtualKey(of: .a) == 0x41 && GuestKeyboardLayout.virtualKey(of: .digit7) == 0x37)
        #expect(GuestKeyboardLayout.virtualKey(of: .space) == nil)
    }

    // Two changes for each held key and each key, a run at a time.
    @Test func countsKeyChangesByRun() throws {
        let runs = try french.runs(typing: "@aZ")
        #expect(runs.map(\.keyChanges) == [6, 2, 4])
        #expect(InputAction.typingDuration(of: [.keystrokes(runs)]) == .milliseconds(120))
    }

    @Test func decodesAsTheAgentsChecksDo() throws {
        let encoded = try JSONEncoder().encode(french)
        #expect(try JSONDecoder().decode(GuestKeyboardLayout.self, from: encoded) == french)
        let spaceless = String(decoding: encoded, as: UTF8.self).replacingOccurrences(
            of: "\"text\":\" \"", with: "\"text\":\"x\"")
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(GuestKeyboardLayout.self, from: Data(spaceless.utf8))
        }
    }
}
