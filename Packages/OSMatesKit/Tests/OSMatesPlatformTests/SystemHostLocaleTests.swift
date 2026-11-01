import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesPlatform

// The Mac's locale and its copies of Apple's layouts, read on this Mac; nothing is changed (ADR-0125).
@Suite(.timeLimit(.minutes(1))) struct SystemHostLocaleTests {
    let host = SystemHostLocale()

    @Test func readsThisMac() async {
        let locale = await host.current()
        #expect(!locale.preferredLanguages.isEmpty)
        #expect(TimeZone(identifier: locale.timeZone) != nil)
        let first = locale.keyboards.first
        #expect(first?.isASCIICapable == true || first == HostKeyboardLayout.abc)
        #expect(locale.keyboards.allSatisfy(\.isApple) && locale.keyboards.count <= 8)
        let installed = Set(await host.installedKeyboardLayouts().map(\.id))
        #expect(locale.keyboards.allSatisfy { installed.contains($0.id) })
        #expect(installed.count > 100 && installed.allSatisfy { $0.hasPrefix("com.apple.keylayout.") })
    }

    @Test func installedLayoutsHaveKeyMaps() async throws {
        for id in ["US", "ABC", "Dvorak", "German", "French", "Russian"].map({ "com.apple.keylayout." + $0 }) {
            let map = try #require(await host.keyMap(of: id, keyboardType: MacKeyMapSamples.ansi), "\(id)")
            #expect(map.layout == id && map.kind == .ansi && !map.entries.isEmpty)
        }
        #expect(await host.keyMap(of: "com.apple.keylayout.Klingon", keyboardType: nil) == nil)
        #expect(await host.keyMap(of: "com.apple.inputmethod.Kotoeri", keyboardType: nil) == nil)
        #expect(await host.keyMap(of: "com.apple.keylayout.German", keyboardType: MacKeyMapSamples.iso)?.kind == .iso)
    }

    @Test func germanTypesCaretGraveAndTildeWithDeadKeys() async throws {
        let german = try #require(
            await host.keyMap(of: "com.apple.keylayout.German", keyboardType: MacKeyMapSamples.ansi))
        for character in ["^", "`", "~"] {
            #expect(try german.runs(typing: character).last?.keys == [.space], "\(character)")
        }
    }

    @Test func frenchCommandAIsTheQPosition() async throws {
        let french = try #require(
            await host.keyMap(of: "com.apple.keylayout.French", keyboardType: MacKeyMapSamples.ansi))
        #expect(french.shortcutKey(for: .a, command: true) == .q)
    }

    @Test func russianCommandLayerGivesLatin() async throws {
        let russian = try #require(
            await host.keyMap(of: "com.apple.keylayout.Russian", keyboardType: MacKeyMapSamples.ansi))
        #expect(russian.shortcutKey(for: .c, command: true) == .c)
        #expect(throws: TypingRefusal.self) { try russian.runs(typing: "c") }
    }

    // A guest names the layout and keyboard type; neither grows the cache past its few maps.
    @Test func keepsAFewMapsWhateverTheGuestNames() async {
        for index in 0..<40 {
            #expect(await host.keyMap(of: "com.apple.keylayout.Nowhere\(index)", keyboardType: index) == nil)
            #expect(await host.keyMap(of: "com.apple.keylayout.Dvorak", keyboardType: index) != nil)
        }
        let (kept, maximum) = await MainActor.run {
            (SystemHostLocale.Cache.maps.map { $0.key }, SystemHostLocale.Cache.maximumMaps)
        }
        #expect(kept.count <= maximum)
        #expect(!kept.contains { $0.contains("Nowhere") }, "a miss is not kept")
    }

    // The fake's tables are this Mac's; a macOS update that changes a layout shows here.
    @Test func theRecordedTablesMatchThisMac() async throws {
        for recorded in MacKeyMapSamples.all + [MacKeyMapSamples.germanISO] {
            let type = recorded.kind == .iso ? MacKeyMapSamples.iso : MacKeyMapSamples.ansi
            let read = try #require(await host.keyMap(of: recorded.layout, keyboardType: type))
            #expect(Set(read.entries) == Set(recorded.entries), "\(recorded.layout)")
        }
    }
}
