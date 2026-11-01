import Foundation
import OSMatesTesting
import Testing

@testable import OSMatesDomain

// Text and shortcuts on a macOS guest's layout, through the Mac's copy of it recorded from this Mac (ADR-0125).
@Suite struct MacKeyMapTests {
    static let printable = String((0x20...0x7E).map { Character(Unicode.Scalar($0)!) })

    @Test func typesEveryPrintableCharacterOnUSABCDvorakGermanAndFrench() throws {
        for map in [
            MacKeyMapSamples.us, MacKeyMapSamples.abc, MacKeyMapSamples.dvorak, MacKeyMapSamples.german,
            MacKeyMapSamples.french,
        ] {
            let runs = try map.runs(typing: Self.printable)
            #expect(!runs.isEmpty, "\(map.layout)")
        }
    }

    @Test func usAndABCRunsEqualTodays() throws {
        let text = Self.printable + "\nab\tC"
        for map in [MacKeyMapSamples.us, MacKeyMapSamples.abc] {
            #expect(try map.runs(typing: text) == USKeyboardLayout.runs(typing: text), "\(map.layout)")
        }
    }

    // On German, ^, ` and ~ come only from a dead key, which Space then gives as itself.
    @Test func typesADeadKeysCharacterWithSpace() throws {
        let german = MacKeyMapSamples.german
        let runs = try german.runs(typing: "a^b")
        #expect(
            runs == [
                KeystrokeRun(keys: [.a]), KeystrokeRun(keys: [.intlBackslash]), KeystrokeRun(keys: [.space, .b]),
            ])
        for character in ["`", "~"] {
            let typed = try german.runs(typing: character)
            #expect(typed.count == 2 && typed.last?.keys == [.space], "\(character): \(typed)")
        }
    }

    @Test func usesTheFewestModifiers() throws {
        // Dvorak: A is its own key; @ needs Shift on the 2 key.
        #expect(
            try MacKeyMapSamples.dvorak.runs(typing: "a@") == [
                KeystrokeRun(keys: [.a]), KeystrokeRun(modifiers: [.shift], keys: [.digit2]),
            ])
        // French: 1 needs Shift on the & key, and @ is a key of its own.
        #expect(
            try MacKeyMapSamples.french.runs(typing: "1@") == [
                KeystrokeRun(modifiers: [.shift], keys: [.digit1]), KeystrokeRun(keys: [.intlBackslash]),
            ])
    }

    @Test func refusesALatinLetterOnRussian() {
        #expect(throws: TypingRefusal.character("a", layout: .macOS("com.apple.keylayout.Russian"))) {
            try MacKeyMapSamples.russian.runs(typing: "фa")
        }
        #expect(throws: TypingRefusal.character("é", layout: .macOS("com.apple.keylayout.Dvorak"))) {
            try MacKeyMapSamples.dvorak.runs(typing: "café")
        }
    }

    // Menus match the character a layout gives under Command.
    @Test func mapsCommandThroughTheCommandLayer() {
        #expect(MacKeyMapSamples.french.shortcutKey(for: .a, command: true) == .q)
        #expect(MacKeyMapSamples.dvorak.shortcutKey(for: .v, command: true) == .period)
        #expect(MacKeyMapSamples.dvorakQwertyCommand.shortcutKey(for: .v, command: true) == .v)
        #expect(MacKeyMapSamples.russian.shortcutKey(for: .c, command: true) == .c)
        #expect(MacKeyMapSamples.us.shortcutKey(for: .q, command: true) == .q)
    }

    @Test func mapsControlThroughThePlainLayer() {
        #expect(MacKeyMapSamples.dvorak.shortcutKey(for: .d, command: false) == .h)
        #expect(MacKeyMapSamples.dvorakQwertyCommand.shortcutKey(for: .d, command: false) == .h)
        #expect(MacKeyMapSamples.russian.shortcutKey(for: .c, command: false) == nil, "no plain key gives c")
    }

    @Test func leavesOptionAndUnmodifiedKeysAsPositions() {
        #expect(MacKeyMapSamples.dvorak.shortcutKey(for: .f1, command: true) == nil)
        #expect(MacKeyMapSamples.dvorak.shortcutKey(for: .space, command: true) == nil)
    }

    // An ISO keyboard swaps the key left of 1 and the one next to left Shift, as macOS names them.
    @Test func readsISOCodesByTheGuestsKind() throws {
        #expect(try MacKeyMapSamples.german.runs(typing: "<") == [KeystrokeRun(keys: [.grave])])
        #expect(try MacKeyMapSamples.germanISO.runs(typing: "<") == [KeystrokeRun(keys: [.intlBackslash])])
        #expect(try MacKeyMapSamples.germanISO.runs(typing: "^").first == KeystrokeRun(keys: [.grave]))
    }

    @Test func onlyUSAndABCTypeAsUS() {
        #expect(MacKeyMap.typesAsUS("com.apple.keylayout.US") && MacKeyMap.typesAsUS("com.apple.keylayout.ABC"))
        #expect(!MacKeyMap.typesAsUS("com.apple.keylayout.USExtended"))
        #expect(!MacKeyMap.typesAsUS("com.apple.keylayout.us"))
        #expect(MacKeyMap.isLayoutID("com.apple.keylayout.DVORAK-QWERTYCMD"))
        #expect(!MacKeyMap.isLayoutID("com.apple.keylayout.<script>") && !MacKeyMap.isLayoutID(""))
        #expect(!MacKeyMap.isLayoutID(String(repeating: "a", count: 129)))
    }
}
