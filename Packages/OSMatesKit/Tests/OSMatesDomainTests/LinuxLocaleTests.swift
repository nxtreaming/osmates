import Foundation
import OSMatesTesting
import Testing

@testable import OSMatesDomain

// What a new Linux machine's cloud-init sets: the request's values, else this Mac's, its layouts mapped as Windows maps
// them (ADR-0165).
@Suite struct LinuxLocaleTests {
    let vietnam = FakeHostLocale.vietnam

    func layout(_ name: String, _ languages: [String], ascii: Bool = true) -> HostKeyboardLayout {
        HostKeyboardLayout(id: HostKeyboardLayout.applePrefix + name, languages: languages, isASCIICapable: ascii)
    }

    func resolve(_ choices: LocaleChoices? = nil, host: HostLocale? = nil, forAgent: Bool = false)
        throws(LinuxLocaleProblems) -> LinuxLocale
    {
        try LinuxLocale.resolve(choices, host: host ?? vietnam, forAgent: forAgent)
    }

    func problems(_ choices: LocaleChoices, host: HostLocale? = nil) -> [MachineRequestProblem] {
        do {
            _ = try resolve(choices, host: host)
            return []
        } catch {
            return error.problems
        }
    }

    // glibc has no en_VN, so the Mac's English keeps its likely region.
    @Test func startsAtTheMacsLanguageZoneAndLayout() throws {
        let locale = try resolve()
        #expect(locale.locale == "en_US.UTF-8" && locale.localeSource == .macLanguage)
        #expect(locale.timeZone == "Asia/Ho_Chi_Minh")
        #expect(locale.keyboards == ["us"] && locale.keyboardSource == .mac)
        #expect(
            locale.summary
                == "Its cloud-init was given locale en_US.UTF-8, time zone Asia/Ho_Chi_Minh, keyboard us.")
    }

    @Test func takesTheMacsRegionWhereGlibcHasIt() throws {
        let berlin = HostLocale(
            timeZone: "Europe/Berlin", language: "de", region: "DE",
            keyboards: [layout("German", ["de"]), HostKeyboardLayout.abc], preferredLanguages: ["de-DE", "en-US"])
        let locale = try resolve(host: berlin)
        #expect(locale.locale == "de_DE.UTF-8" && locale.localeSource == .mac)
        #expect(locale.keyboards == ["de", "us"])
        // en-GB in Germany: glibc has no en_DE, and the tag names GB.
        var british = berlin
        british.preferredLanguages = ["en-GB"]
        #expect(try resolve(host: british).locale == "en_GB.UTF-8")
    }

    @Test func takesALanguageAndARegionGiven() throws {
        let given = try resolve(LocaleChoices(languages: ["fr"], region: "CA", timeZone: "europe/paris"))
        #expect(given.locale == "fr_CA.UTF-8" && given.localeSource == .chosen)
        #expect(given.timeZone == "Europe/Paris")
        #expect(try resolve(LocaleChoices(languages: ["pt-BR"])).locale == "pt_BR.UTF-8")
        #expect(try resolve(LocaleChoices(region: "en_GB")).locale == "en_GB.UTF-8")
        // A language alone keeps the Mac's region where glibc has it, else its own.
        #expect(try resolve(LocaleChoices(languages: ["vi"])).locale == "vi_VN.UTF-8")
        #expect(try resolve(LocaleChoices(languages: ["de"])).locale == "de_DE.UTF-8")
    }

    // zh-Hant is written in Taiwan and Hong Kong, never Singapore.
    @Test func keepsTheScriptTheTagNames() throws {
        var singapore = vietnam
        singapore.region = "SG"
        #expect(try resolve(LocaleChoices(languages: ["zh-Hant"]), host: singapore).locale == "zh_TW.UTF-8")
        #expect(try resolve(LocaleChoices(languages: ["zh-Hans"]), host: singapore).locale == "zh_SG.UTF-8")
        #expect(try resolve(LocaleChoices(languages: ["zh-HK"])).locale == "zh_HK.UTF-8")
    }

    @Test func refusesWhatGlibcAndTheTableLack() {
        #expect(
            problems(LocaleChoices(languages: ["en"], region: "VN"))
                == [
                    MachineRequestProblem(
                        .language, .unknownLinuxLocale("en_VN", regions: LinuxLocales.regions(of: "en")))
                ])
        #expect(problems(LocaleChoices(region: "VN")).map(\.field) == [.region])
        #expect(
            problems(LocaleChoices(languages: ["en", "fr"])) == [MachineRequestProblem(.language, .oneLinuxLanguage)])
        #expect(problems(LocaleChoices(region: "XX")) == [MachineRequestProblem(.region, .unknownLinuxRegion("XX"))])
        #expect(
            problems(LocaleChoices(timeZone: "Mars/Olympus"))
                == [MachineRequestProblem(.timeZone, .unknownLinuxTimeZone("Mars/Olympus"))])
        #expect(
            problems(LocaleChoices(keyboards: ["colemak"]))
                == [MachineRequestProblem(.keyboard, .unknownLinuxKeyboard("colemak"))])
        #expect(
            problems(LocaleChoices(keyboards: ["fr", "de", "it", "es", "pt"]))
                == [MachineRequestProblem(.keyboard, .tooManyKeyboards(maximum: 4))])
        #expect(
            problems(LocaleChoices(keyboards: ["ru", "ua", "by", "gr"]))
                == [MachineRequestProblem(.keyboard, .linuxKeyboardsNeedUS(maximum: 3))])
        #expect(LinuxLocales.regions(of: "en").contains("GB") && !LinuxLocales.regions(of: "en").contains("VN"))
    }

    // A language glibc has no locale of leaves the image's own when it is the Mac's.
    @Test func leavesTheImagesLocaleForAMacLanguageGlibcLacks() throws {
        var latin = vietnam
        latin.preferredLanguages = ["la"]
        let locale = try resolve(host: latin)
        #expect(locale.locale == nil)
        #expect(locale.summary.hasSuffix("; the locale stays the image's."))
        #expect(problems(LocaleChoices(languages: ["la"])).map(\.reason) == [.unknownLinuxLocale("la_VN", regions: [])])
    }

    // Fedora Cloud holds English locales alone: another given language is refused, and the Mac's leaves the image's.
    @Test func staysWithinTheLocalesOfAnImageThatCannotGenerateOthers() throws {
        let berlin = HostLocale(
            timeZone: "Europe/Berlin", language: "de", region: "DE", keyboards: [layout("German", ["de"])],
            preferredLanguages: ["de-DE"])
        let english = ["en"]
        let mac = try LinuxLocale.resolve(nil, host: berlin, forAgent: false, languages: english)
        #expect(mac.locale == nil && mac.keyboards == ["de"] && mac.timeZone == "Europe/Berlin")
        let british = try LinuxLocale.resolve(
            LocaleChoices(languages: ["en"], region: "GB"), host: berlin, forAgent: false, languages: english)
        #expect(british.locale == "en_GB.UTF-8")
        func problems(_ choices: LocaleChoices) -> [MachineRequestProblem] {
            do {
                _ = try LinuxLocale.resolve(choices, host: berlin, forAgent: false, languages: english)
                return []
            } catch {
                return error.problems
            }
        }
        #expect(
            problems(LocaleChoices(languages: ["de"]))
                == [MachineRequestProblem(.language, .linuxLanguageNotInImage("de", languages: english))])
        #expect(
            problems(LocaleChoices(region: "AT"))
                == [MachineRequestProblem(.region, .linuxLanguageNotInImage("de", languages: english))])
    }

    @Test func anAgentsMachineGetsUS() throws {
        let berlin = HostLocale(
            timeZone: "Europe/Berlin", language: "de", region: "DE", keyboards: [layout("German", ["de"])])
        let locale = try resolve(host: berlin, forAgent: true)
        #expect(locale.keyboards == ["us"] && locale.keyboardSource == .agent)
        #expect(locale.locale == "de_DE.UTF-8")
        #expect(try resolve(LocaleChoices(keyboards: ["de"]), host: berlin, forAgent: true).keyboards == ["de"])
    }
}

// One mapping: a Mac layout goes to its Windows keyboard, and that keyboard to xkeyboard-config's layout (ADR-0165).
@Suite struct LinuxKeyboardsTests {
    @Test func mapsTheMacsLayoutsThroughTheirWindowsKeyboards() {
        let mac = [
            HostKeyboardLayout(id: "com.apple.keylayout.Dvorak", languages: ["en"], isASCIICapable: true),
            HostKeyboardLayout(id: "com.apple.keylayout.French", languages: ["fr"], isASCIICapable: true),
            HostKeyboardLayout(id: "com.apple.keylayout.ABC", languages: ["en"], isASCIICapable: true),
            HostKeyboardLayout(id: "com.apple.keylayout.US", languages: ["en"], isASCIICapable: true),
            HostKeyboardLayout(id: "com.apple.keylayout.Turkish", languages: ["tr"], isASCIICapable: true),
        ]
        #expect(LinuxKeyboards.keyboards(for: mac) == ["us(dvorak)", "fr", "us", "tr(f)"])
        for layout in mac {
            let windows = WindowsKeyboards.identifier(forAppleLayout: layout.id, languages: layout.languages)
            #expect(
                LinuxKeyboards.layout(forAppleLayout: layout.id, languages: layout.languages)
                    == windows.flatMap { LinuxKeyboards.byWindowsKeyboard[$0] })
        }
    }

    // An Apple layout the table lacks goes by its language's Windows keyboard, as for Windows.
    @Test func mapsAnotherLayoutByItsLanguage() {
        let swissGerman = HostKeyboardLayout(
            id: "com.apple.keylayout.German-Swiss-Unknown", languages: ["de"], isASCIICapable: true)
        #expect(LinuxKeyboards.keyboards(for: [swissGerman]) == ["de"])
        #expect(LinuxKeyboards.keyboards(for: []) == ["us"])
    }

    @Test func putsUSFirstWhenTheFirstTypesNoASCII() throws {
        let russian = HostKeyboardLayout(id: "com.apple.keylayout.Russian", languages: ["ru"], isASCIICapable: false)
        #expect(LinuxKeyboards.keyboards(for: [russian]) == ["us", "ru"])
        #expect(try LinuxKeyboards.parse(["ru", "fr"]) == ["us", "ru", "fr"])
        #expect(try LinuxKeyboards.parse(["com.apple.keylayout.Dvorak", "de"]) == ["us(dvorak)", "de"])
        #expect(try LinuxKeyboards.parse(["fr", " fr "]) == ["fr"])
    }

    @Test func everyLayoutIsXkeyboardConfigsAndEveryKeyboardWindows() {
        for (identifier, layout) in LinuxKeyboards.byWindowsKeyboard {
            #expect(WindowsKeyboards.keyboard(identifier) != nil, "\(identifier)")
            #expect(layout.wholeMatch(of: /[a-z]{2,5}(\([a-z0-9_-]+\))?/) != nil, "\(layout)")
        }
        #expect(LinuxKeyboards.name(of: "fr") == "French")
        #expect(LinuxKeyboards.name(of: "us(dvorak)") == "United States-Dvorak")
        #expect(LinuxKeyboards.isASCIICapable("fr") && !LinuxKeyboards.isASCIICapable("ru"))
    }

    @Test func givesCloudInitLayoutsVariantsAndTheSwitch() {
        #expect(LinuxKeyboards.cloudConfig(["de"]).map { "\($0.0)=\($0.1)" } == ["layout=de"])
        #expect(
            LinuxKeyboards.cloudConfig(["us", "fr(azerty)"]).map { "\($0.0)=\($0.1)" }
                == ["layout=us,fr", "variant=,azerty", "options=grp:alt_shift_toggle"])
        let parts = LinuxKeyboards.parts(of: "us(dvorak-r)")
        #expect(parts.layout == "us" && parts.variant == "dvorak-r")
    }

    // From xkeyboard-config's symbols: the key that gives v on each layout that moves it.
    @Test func pastesWithTheKeyThatGivesV() {
        #expect(LinuxKeyboards.pasteKey(for: "us") == .v)
        #expect(LinuxKeyboards.pasteKey(for: "fr,us") == .v)
        #expect(LinuxKeyboards.pasteKey(for: "us(dvorak)") == .period)
        #expect(LinuxKeyboards.pasteKey(for: "us(dvorak-r),fr") == .comma)
        #expect(LinuxKeyboards.pasteKey(for: "us(dvorak-l)") == .v)
        #expect(LinuxKeyboards.pasteKey(for: "tr(f)") == .c)
    }
}
