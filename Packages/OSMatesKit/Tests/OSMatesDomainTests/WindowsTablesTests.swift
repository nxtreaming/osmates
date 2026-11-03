import Foundation
import Testing

@testable import OSMatesDomain

@Suite struct WindowsKeyboardsTests {
    @Test func identifiersAreUniqueAndSayWhetherTheyTypeASCII() {
        let identifiers = WindowsKeyboards.all.map(\.identifier)
        #expect(identifiers.count == 209 && Set(identifiers).count == identifiers.count)
        #expect(identifiers.allSatisfy { $0.count == 8 && $0.allSatisfy(\.isHexDigit) })
        for ascii in ["00000409", "0000040C", "00000407", "00000411", "00000412", "0000042A", "00020409"] {
            #expect(WindowsKeyboards.keyboard(ascii)?.isASCIICapable == true, "\(ascii)")
        }
        for other in ["00000419", "00000408", "00000401", "0000040D", "0000041E", "0000042C", "0001042C", "00000442"] {
            #expect(WindowsKeyboards.keyboard(other)?.isASCIICapable == false, "\(other)")
        }
    }

    @Test func mapsApplesLayouts() {
        let mapped: [String: String] = [
            "ABC": "00000409", "US": "00000409", "British": "00000809", "French": "0000040C",
            "SwissFrench": "0000100C", "SwissGerman": "00000807", "German": "00000407", "Dvorak": "00010409",
            "USInternational-PC": "00020409", "CanadianFrench-PC": "00001009", "Vietnamese": "0000042A",
            "Russian": "00000419", "KANA": "00000411",
        ]
        for (apple, windows) in mapped {
            #expect(
                WindowsKeyboards.identifier(forAppleLayout: "com.apple.keylayout.\(apple)", languages: []) == windows)
        }
        #expect(WindowsKeyboards.appleLayouts.values.allSatisfy { WindowsKeyboards.keyboard($0) != nil })
        // A layout outside the table takes its language's first keyboard, never an input method.
        #expect(WindowsKeyboards.identifier(forAppleLayout: "com.example.Other", languages: ["de"]) == "00000407")
        #expect(WindowsKeyboards.identifier(forAppleLayout: "com.example.Other", languages: ["vi"]) == "0000042A")
        #expect(WindowsKeyboards.identifier(forAppleLayout: "com.example.Other", languages: ["ja"]) == nil)
        #expect(WindowsKeyboards.byLanguage.values.allSatisfy { WindowsKeyboards.keyboard($0) != nil })
    }

    @Test func refusesMalformedLists() throws {
        // A tag with a region names no keyboard: its region's keyboard can differ from the language's default.
        let regions = [["fr-FR"], ["en-GB"], ["de-CH"]]
        let languages = [
            ["0000:0000040C"], ["\u{FF10}\u{FF14}\u{FF10}\u{FF19}:0000040C"], ["1000:0000040C"], ["+409:0000040C"],
            ["-409:0000040C"],
        ]
        for entries in [[""], ["0409:"], ["409:0000040C"], ["1234567"], ["fr_FR!"], ["zz-ZZ"], ["zz"]] + regions
            + languages
        {
            #expect(throws: MachineRequestProblem.Reason.self, "\(entries)") {
                try WindowsKeyboards.parse(entries, displayLanguage: "en-US")
            }
        }
        #expect(try WindowsKeyboards.parse(["040c:0000040c"], displayLanguage: "en-US") == ["040C:0000040C"])
        #expect(
            try WindowsKeyboards.parse(["FR", "00000807"], displayLanguage: "en-US") == [
                "0409:0000040C", "0409:00000807",
            ])
    }
}

@Suite struct WindowsLocalesTests {
    // [MS-LCID] section 2.2, updated 2024-04-23: 581 tags with a region.
    @Test func holdsMSLCIDsTagsWithARegion() {
        let tags = WindowsLocales.tags.map(\.tag)
        #expect(tags.count == 581 && Set(tags.map { $0.lowercased() }).count == tags.count)
        #expect(WindowsLocales.listed("en-de") == "en-DE" && WindowsLocales.lcid(of: "en-DE") == 0x1000)
        #expect(WindowsLocales.listed("en-VN") == nil && WindowsLocales.listed("zh-Hans-CN") == nil)
        #expect(WindowsLocales.lcid(of: "vi-VN") == 0x042A && WindowsLocales.lcid(of: "sr-Latn-RS") == 0x241A)
        #expect(WindowsLocales.lcid(of: "es-419") == 0x580A && WindowsLocales.listed("zh-CN") == "zh-CN")
        #expect(WindowsLocales.languageID(of: "de-DE") == "0407" && WindowsLocales.languageID(of: "en-DE") == "0409")
    }
}

@Suite struct WindowsTimeZonesTests {
    // CLDR release-49: 142 Windows IDs at territory 001, and every name of a zone maps.
    @Test func mapsIANAZonesToWindowsIDs() {
        #expect(WindowsTimeZones.zones.count == 142)
        #expect(WindowsTimeZones.windowsID(forIANA: "Asia/Saigon") == "SE Asia Standard Time")
        #expect(WindowsTimeZones.windowsID(forIANA: "Asia/Ho_Chi_Minh") == "SE Asia Standard Time")
        #expect(WindowsTimeZones.windowsID(forIANA: "Asia/Calcutta") == "India Standard Time")
        #expect(WindowsTimeZones.windowsID(forIANA: "Asia/Kolkata") == "India Standard Time")
        #expect(WindowsTimeZones.windowsID(forIANA: "Europe/Kyiv") == "FLE Standard Time")
        #expect(WindowsTimeZones.windowsID(forIANA: "Etc/UTC") == "UTC")
        #expect(WindowsTimeZones.windowsID(forIANA: "Mars/Base") == nil)
        #expect(WindowsTimeZones.windowsID(matching: "utc") == "UTC")
    }

    @Test func everyGoldenZoneOpens() {
        for (windows, zone) in WindowsTimeZones.zones {
            #expect(TimeZone(identifier: zone) != nil, "\(windows) \(zone)")
        }
    }
}
