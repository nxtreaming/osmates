import Foundation
import OSMatesTesting
import Testing

@testable import OSMatesDomain

// What a new macOS machine's set-up sets: the request's values, else this Mac's (ADR-0125).
@Suite struct MacOSLocaleTests {
    let vietnam = FakeHostLocale.vietnam
    let installed = MacKeyMapSamples.layouts

    func resolve(_ choices: LocaleChoices? = nil, host: HostLocale? = nil, forAgent: Bool = false)
        throws(MacOSLocaleProblems) -> MacOSLocale
    {
        try MacOSLocale.resolve(choices, host: host ?? vietnam, installed: installed, forAgent: forAgent)
    }

    func problems(_ choices: LocaleChoices) -> [MachineRequestProblem] {
        do {
            _ = try resolve(choices)
            return []
        } catch {
            return error.problems
        }
    }

    @Test func startsAtTheMacsLocale() throws {
        let locale = try resolve()
        #expect(locale.languages == ["en-VN", "vi-VN"])
        #expect(locale.region == "VN" && locale.locale == "en_VN")
        #expect(locale.timeZone == "Asia/Ho_Chi_Minh")
        #expect(locale.keyboardLayouts == ["com.apple.keylayout.ABC"])
        #expect(locale.systemLanguage == "en" && locale.notSet == nil)
    }

    @Test func leavesOutInputMethodsAndOtherVendorsLayouts() {
        let enabled = [
            HostKeyboardLayout(
                id: "com.apple.inputmethod.VietnameseIM.VietnameseTelex", languages: ["vi"], isASCIICapable: true),
            HostKeyboardLayout(id: "org.sil.keylayout.Ethiopic", languages: ["am"], isASCIICapable: false),
            HostKeyboardLayout(id: "com.apple.keylayout.French", languages: ["fr"], isASCIICapable: true),
            HostKeyboardLayout.abc,
        ]
        let kept = HostKeyboardLayout.forNewMachines(enabled, current: "com.apple.keylayout.ABC")
        #expect(kept.map(\.id) == ["com.apple.keylayout.ABC", "com.apple.keylayout.French"])
    }

    @Test func fallsBackToABC() throws {
        #expect(HostKeyboardLayout.forNewMachines([], current: nil) == [.abc])
        let ethiopic = HostKeyboardLayout(id: "org.sil.keylayout.Ethiopic", languages: [], isASCIICapable: false)
        #expect(HostKeyboardLayout.forNewMachines([ethiopic], current: nil) == [.abc])
        var mac = vietnam
        mac.keyboards = []
        #expect(try resolve(host: mac).keyboardLayouts == ["com.apple.keylayout.ABC"])
    }

    // An agent's key names are positions on a U.S. keyboard (ADR-0054 point 4).
    @Test func anAgentsMachineGetsUSAlone() throws {
        var mac = vietnam
        mac.keyboards = [MacKeyMapSamples.layouts[5], .abc]
        let locale = try resolve(host: mac, forAgent: true)
        #expect(locale.keyboardLayouts == ["com.apple.keylayout.US"])
        #expect(locale.languages == ["en-VN", "vi-VN"] && locale.timeZone == "Asia/Ho_Chi_Minh")
        #expect(
            try resolve(LocaleChoices(keyboards: ["French"]), forAgent: true).keyboardLayouts.first
                == "com.apple.keylayout.French")
    }

    @Test func addsABCWhenNoLayoutTypesLatin() throws {
        #expect(
            try resolve(LocaleChoices(keyboards: ["Russian"])).keyboardLayouts == [
                "com.apple.keylayout.Russian", "com.apple.keylayout.ABC",
            ])
        #expect(try resolve(LocaleChoices(keyboards: ["Russian", "German"])).keyboardLayouts.count == 2)
    }

    // ABC counts within the 8 layouts the agent takes.
    @Test func leavesRoomForABC() throws {
        let cyrillic = (1...8).map {
            HostKeyboardLayout(id: "com.apple.keylayout.Cyrillic\($0)", languages: ["ru"], isASCIICapable: false)
        }
        let ids = cyrillic.map(\.id)
        #expect(
            throws: MacOSLocaleProblems(problems: [MachineRequestProblem(.keyboard, .keyboardsNeedLatin(maximum: 7))])
        ) {
            try MacOSLocale.resolve(
                LocaleChoices(keyboards: ids), host: vietnam, installed: cyrillic + [.abc], forAgent: false)
        }
        let seven = try MacOSLocale.resolve(
            LocaleChoices(keyboards: Array(ids.prefix(7))), host: vietnam, installed: cyrillic + [.abc],
            forAgent: false)
        #expect(seven.keyboardLayouts == Array(ids.prefix(7)) + ["com.apple.keylayout.ABC"])
        var mac = vietnam
        mac.keyboards = cyrillic
        let mine = try MacOSLocale.resolve(nil, host: mac, installed: cyrillic + [.abc], forAgent: false)
        #expect(
            mine.keyboardLayouts == Array(ids.prefix(7)) + ["com.apple.keylayout.ABC"], "the Mac's give up their last")
    }

    // As macOS composes AppleLocale: the first language's code and script, with the region.
    @Test func composesTheLocaleAsFoundationDoes() throws {
        for (language, region) in [("de-DE", "DE"), ("en-GB", "DE"), ("zh-Hans-CN", "CN"), ("en-US", "GB")] {
            let tag = Locale.Language.Components(identifier: language)
            let foundation = Locale(
                components: Locale.Components(
                    languageCode: tag.languageCode, script: tag.script, languageRegion: Locale.Region(region)))
            #expect(MacOSLocale.locale(language: language, region: region) == foundation.identifier(.icu))
        }
        #expect(MacOSLocale.locale(language: "en-US", region: "GB") == "en_GB")
        #expect(try resolve(LocaleChoices(languages: ["en-US", "en-GB"], region: "GB")).locale == "en_GB")
    }

    @Test func takesARegionCodeOrALocale() throws {
        #expect(try resolve(LocaleChoices(region: "gb")).region == "GB")
        #expect(try resolve(LocaleChoices(region: "150")).region == "150")
        #expect(try resolve(LocaleChoices(region: "de_DE")).region == "DE")
        #expect(try resolve(LocaleChoices(region: "en-DE")).region == "DE")
    }

    @Test func takesALayoutByItsShortName() throws {
        #expect(try resolve(LocaleChoices(keyboards: ["Dvorak"])).keyboardLayouts == ["com.apple.keylayout.Dvorak"])
        #expect(try resolve(LocaleChoices(keyboards: ["dvorak"])).keyboardLayouts == ["com.apple.keylayout.Dvorak"])
        #expect(
            try resolve(LocaleChoices(keyboards: ["com.apple.keylayout.French", "British"])).keyboardLayouts == [
                "com.apple.keylayout.French", "com.apple.keylayout.British",
            ])
    }

    @Test func refusesAnInputMethodAndAnotherVendorsLayout() {
        #expect(
            problems(LocaleChoices(keyboards: ["com.apple.inputmethod.Kotoeri"])) == [
                MachineRequestProblem(.keyboard, .unknownMacKeyboard("com.apple.inputmethod.Kotoeri", .inputMethod))
            ])
        #expect(
            problems(LocaleChoices(keyboards: ["org.example.layout"])) == [
                MachineRequestProblem(.keyboard, .unknownMacKeyboard("org.example.layout", .otherVendor))
            ])
        #expect(
            problems(LocaleChoices(keyboards: ["Klingon"])) == [
                MachineRequestProblem(.keyboard, .unknownMacKeyboard("Klingon", .notInstalled))
            ])
    }

    @Test func refusesUnknownValuesNamingThem() {
        #expect(
            problems(LocaleChoices(languages: ["xx-YY"], region: "Atlantis", timeZone: "Mars/Base")) == [
                MachineRequestProblem(.language, .unknownLanguage("xx-YY")),
                MachineRequestProblem(.region, .unknownMacRegion("Atlantis")),
                MachineRequestProblem(.timeZone, .unknownMacTimeZone("Mars/Base")),
            ])
        #expect(
            problems(LocaleChoices(languages: ["en GB"])) == [
                MachineRequestProblem(.language, .unknownLanguage("en GB"))
            ])
        for problem in problems(LocaleChoices(languages: ["xx"], keyboards: ["org.example.layout"])) {
            #expect(problem.description.contains("xx") || problem.description.contains("org.example.layout"))
        }
    }

    @Test func keepsAtMost16LanguagesAnd8Keyboards() {
        let languages = Locale.Language.systemLanguages.prefix(17).map(\.minimalIdentifier)
        #expect(
            problems(LocaleChoices(languages: languages)) == [
                MachineRequestProblem(.language, .tooManyLanguages(maximum: 16))
            ])
        #expect(
            problems(LocaleChoices(keyboards: Array(repeating: "US", count: 9))) == [
                MachineRequestProblem(.keyboard, .tooManyKeyboards(maximum: 8))
            ])
    }

    // languagesetup takes a language macOS ships its menus in, as the account's apps resolve theirs; en-VN gives en.
    @Test func picksASystemLanguageMacOSShips() {
        let system = ["en", "en-GB", "fr", "fr-CA", "zh-Hans", "vi"].map(Locale.Language.init(identifier:))
        #expect(MacOSLocale.systemLanguage(for: ["en-VN", "vi-VN"], among: system) == "en")
        #expect(MacOSLocale.systemLanguage(for: ["en-GB", "en-US"], among: system) == "en-GB")
        #expect(MacOSLocale.systemLanguage(for: ["fr-FR"], among: system) == "fr")
        #expect(MacOSLocale.systemLanguage(for: [], among: system) == "en")
        let shipped = Locale.Language.systemLanguages
        #expect(MacOSLocale.systemLanguage(for: ["es-MX"], among: shipped) == "es-419")
        #expect(MacOSLocale.systemLanguage(for: ["is", "en-GB"], among: shipped) == "en-GB", "the next one counts")
        #expect(MacOSLocale.systemLanguage(for: ["en-IE"], among: shipped) == "en-GB")
    }

    @Test func keepsTheLayoutsTheGuestTookAndNamesOnlyWhatWasSent() {
        var locale = FakeHostLocale.london
        locale.keyboardLayouts = ["com.apple.keylayout.Dvorak", "com.apple.keylayout.ABC"]
        let reported = MacOSLocale.NotSet(
            timeZone: "Mars/Base\u{1B}[2J", systemLanguage: locale.systemLanguage,
            keyboardLayouts: ["com.apple.keylayout.Dvorak", "\u{1B}]52;c;x\u{07}"])
        let notSet = locale.notSet(among: reported)
        #expect(
            notSet
                == MacOSLocale.NotSet(
                    systemLanguage: locale.systemLanguage, keyboardLayouts: ["com.apple.keylayout.Dvorak"]))
        locale.notSet = notSet
        #expect(locale.takenKeyboardLayouts == ["com.apple.keylayout.ABC"])
    }

    @Test func saysWhatTheGuestDidNotTake() {
        var locale = FakeHostLocale.london
        #expect(
            locale.summary
                == "Set up with languages en-US, en-GB, region en_GB, time zone Europe/London, keyboard "
                + "com.apple.keylayout.Dvorak.")
        locale.notSet = MacOSLocale.NotSet(timeZone: "Europe/London", keyboardLayouts: ["com.apple.keylayout.Dvorak"])
        #expect(
            locale.summary.hasSuffix(
                "; the guest did not take time zone Europe/London, keyboard com.apple.keylayout.Dvorak."))
    }

    @Test func parsesTheCommandLinesLists() {
        #expect(LocaleChoices.parse(language: nil, region: nil, keyboard: nil, timeZone: nil) == nil)
        #expect(
            LocaleChoices.parse(
                language: "en-US, en-GB", region: "GB", keyboard: "Dvorak,ABC", timeZone: "Europe/London")
                == LocaleChoices(
                    languages: ["en-US", "en-GB"], region: "GB", keyboards: ["Dvorak", "ABC"], timeZone: "Europe/London"
                ))
    }
}
