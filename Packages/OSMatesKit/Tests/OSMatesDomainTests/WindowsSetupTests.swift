import Foundation
import OSMatesTesting
import Testing

@testable import OSMatesDomain

@Suite struct WindowsEditionTests {
    // Microsoft's page of KMS client setup keys for Windows 11, as of 2026-04-02, without Enterprise G and G N, which
    // OSMates names no edition for.
    @Test func setupKeysAreMicrosoftsForTheEditionsNamed() {
        #expect(WindowsEdition.setupKeys.count == 10)
        #expect(WindowsEdition.setupKeys.keys.allSatisfy { WindowsEdition.names[$0] != nil })
        #expect(WindowsEdition.setupKeys["Professional"] == "W269N-WFGWX-YVC9B-4J6C9-T83GX")
        #expect(WindowsEdition.setupKeys["Education"] == "NW6C2-QMPVW-D7KKK-3GKT6-VCFB2")
        #expect(WindowsEdition.setupKeys["Enterprise"] == "NPPR9-FWDCX-D2C8J-H872K-2YT43")
        #expect(WindowsEdition.setupKeys["Core"] == nil && WindowsEdition.setupKeys["EnterpriseEval"] == nil)
        #expect(WindowsEdition.setupKeys.values.allSatisfy { WindowsProductKey.normalized($0) == $0 })
    }

    // The layout last used that types ASCII leads; the rest keep their order, once each.
    @Test func ordersTheMacsLayoutsByTheLastUsed() {
        let layouts = ["ABC", "French", "Russian", "French"].map {
            HostKeyboardLayout(id: "com.apple.keylayout.\($0)", languages: [], isASCIICapable: $0 != "Russian")
        }
        let ids = { (current: String?) in
            HostKeyboardLayout.ordered(layouts, current: current).map {
                $0.id.replacingOccurrences(of: "com.apple.keylayout.", with: "")
            }
        }
        #expect(ids("com.apple.keylayout.French") == ["French", "ABC", "Russian"])
        #expect(ids("com.example.Gone") == ["ABC", "French", "Russian"])
        #expect(ids(nil) == ["ABC", "French", "Russian"])
    }

    // Microsoft's table, kept to what Get-TargetEditions listed for Arm64 26300's Pro on day 0.
    @Test func upgradesAreTheTableWithinDayZerosTargets() {
        let dayZero: Set = [
            "Education", "ProfessionalCountrySpecific", "ProfessionalEducation", "ProfessionalSingleLanguage",
            "ProfessionalWorkstation", "Enterprise", "IoTEnterprise", "IoTEnterpriseK", "ServerRdsh", "CloudEdition",
        ]
        let table: Set = ["ProfessionalWorkstation", "ProfessionalEducation", "Education", "Enterprise"]
        #expect(Set(WindowsEdition.upgrades.keys) == ["Professional"])
        #expect((WindowsEdition.upgrades["Professional"] ?? []) == table.intersection(dayZero))
    }

    @Test func choicesForMicrosoftsISO() throws {
        let choices = WindowsEdition.choices(in: WindowsMediaSamples.microsoft26300)
        #expect(
            choices.map(\.editionID) == [
                "Professional", "Core", "CoreSingleLanguage", "ProfessionalWorkstation", "ProfessionalEducation",
                "Education", "Enterprise",
            ])
        let pro = try #require(choices.first)
        #expect(pro.image == 3 && pro.upgradeKey == nil && !pro.needsProductKey)
        #expect(choices.filter(\.needsProductKey).map(\.editionID) == ["Core", "CoreSingleLanguage"])
        let education = choices.first { $0.editionID == "Education" }
        #expect(education?.image == 3 && education?.upgradeKey == "NW6C2-QMPVW-D7KKK-3GKT6-VCFB2")
        #expect(choices.map(\.name).contains("Windows 11 Pro for Workstations"))
    }

    // Day 0 measured Pro's targets alone, so Pro N's image installs as itself and reaches nothing.
    @Test func proNInstallsWithoutUpgrades() {
        let media = WindowsMedia(
            imageFile: .wim,
            images: [WindowsImage(index: 1, editionID: "ProfessionalN", build: 26300, languages: ["en-GB"])])
        #expect(WindowsEdition.choices(in: media).map(\.editionID) == ["ProfessionalN"])
    }

    @Test func leavesOutEditionsItDoesNotName() {
        let media = WindowsMedia(
            imageFile: .wim,
            images: [
                WindowsImage(index: 1, editionID: "ServerRdsh", build: 26300, languages: ["en-US"]),
                WindowsImage(index: 2, editionID: "Professional", build: 26300, languages: ["en-US"]),
            ])
        #expect(!WindowsEdition.choices(in: media).contains { $0.editionID == "ServerRdsh" })
        #expect(!media.images[0].isInstallable)
    }

    @Test func matchesEditionIDsAndShortNamesWithoutCase() {
        #expect(WindowsEdition.editionID(matching: "education") == "Education")
        #expect(WindowsEdition.editionID(matching: "PROFESSIONAL") == "Professional")
        #expect(WindowsEdition.editionID(matching: "pro-workstations") == "ProfessionalWorkstation")
        #expect(WindowsEdition.editionID(matching: "Windows 11 Pro") == nil)
        #expect(WindowsEdition.defaultEditionID == "Professional")
    }
}

@Suite struct WindowsSetupTests {
    let media = WindowsMediaSamples.microsoft26300
    let vietnam = FakeHostLocale.vietnam

    func resolve(
        _ choices: WindowsChoices = WindowsChoices(), locale: LocaleChoices = LocaleChoices(), key: String? = nil,
        host: HostLocale? = nil, media: WindowsMedia? = nil, forAgent: Bool = false
    ) throws(WindowsChoiceProblems) -> WindowsSetup {
        try WindowsSetup.resolve(
            choices, locale: locale, productKey: key, media: media ?? self.media, host: host ?? vietnam,
            forAgent: forAgent)
    }

    func problems(
        _ choices: WindowsChoices = WindowsChoices(), locale: LocaleChoices = LocaleChoices(), key: String? = nil
    ) -> [MachineRequestProblem] {
        do {
            _ = try resolve(choices, locale: locale, key: key)
            return []
        } catch {
            return error.problems
        }
    }

    func host(_ language: String?, _ script: String? = nil, _ region: String?, layouts: [String] = ["ABC"])
        -> HostLocale
    {
        HostLocale(
            timeZone: "Asia/Ho_Chi_Minh", language: language, script: script, region: region,
            keyboards: layouts.map {
                HostKeyboardLayout(id: "com.apple.keylayout.\($0)", languages: [], isASCIICapable: true)
            })
    }

    @Test func installsEducationAsProWithItsUpgradeKey() throws {
        let setup = try resolve(WindowsChoices(edition: "education"))
        #expect(setup.imageIndex == 3 && setup.imageEditionID == "Professional" && setup.edition == "Education")
        #expect(setup.setupKey == "W269N-WFGWX-YVC9B-4J6C9-T83GX")
        #expect(setup.upgradeKey == "NW6C2-QMPVW-D7KKK-3GKT6-VCFB2" && setup.isUpgrade)
        #expect(setup.build == "26300.9457")
    }

    @Test func takesThePersonsKeyOnlyWhereItsImageIs() throws {
        #expect(problems(WindowsChoices(edition: "home")) == [MachineRequestProblem(.productKey, .productKeyRequired)])
        let home = try resolve(WindowsChoices(edition: "home"), key: "abcde-fghij-klmno-pqrst-uvwxy")
        #expect(home.imageIndex == 1 && home.usesProductKey && home.setupKey == nil)
        #expect(
            problems(WindowsChoices(edition: "education"), key: "ABCDE-FGHIJ-KLMNO-PQRST-UVWXY") == [
                MachineRequestProblem(.productKey, .productKeyForUpgrade)
            ])
        for malformed in ["ABCDE-FGHIJ-KLMNO-PQRST", "ABCDE-FGHIJ-KLMNO-PQRST-UVWX!", "ÀBCDE-FGHIJ-KLMNO-PQRST-UVWXY"] {
            #expect(
                problems(WindowsChoices(), key: malformed) == [MachineRequestProblem(.productKey, .productKeyMalformed)]
            )
        }
        #expect(WindowsProductKey.normalized(" abcde-fghij-klmno-pqrst-uvwxy\n") == "ABCDE-FGHIJ-KLMNO-PQRST-UVWXY")
        #expect(
            problems(WindowsChoices(edition: "enterprise-ltsc")) == [
                MachineRequestProblem(
                    .edition, .editionNotOnMedia(available: WindowsEdition.choices(in: media).map(\.name)))
            ])
    }

    @Test func aLanguageTheImageLacksListsItsOwn() {
        #expect(
            problems(locale: LocaleChoices(languages: ["de-DE"])) == [
                MachineRequestProblem(.language, .languageNotOnMedia(available: ["en-US"]))
            ])
        #expect(
            problems(locale: LocaleChoices(languages: ["en-US", "de-DE"])) == [
                MachineRequestProblem(.language, .oneDisplayLanguage)
            ])
    }

    @Test func regionFormatsFollowTheMac() throws {
        let cases: [(String?, String?, String?, String, WindowsSetup.RegionSource)] = [
            ("en", nil, "DE", "en-DE", .macLocale), ("en", nil, "VN", "vi-VN", .macRegion),
            ("en", nil, "001", "en-001", .macLocale), ("zh", "Hans", "CN", "zh-CN", .macLocale),
            ("sr", "Latn", "RS", "sr-Latn-RS", .macLocale), ("vi", nil, "VN", "vi-VN", .macLocale),
            ("fr", nil, "CH", "fr-CH", .macLocale),
        ]
        for (language, script, region, tag, source) in cases {
            let setup = try resolve(host: host(language, script, region))
            #expect(setup.region == tag && setup.regionSource == source, "\(language ?? "") \(region ?? "")")
        }
        #expect(try resolve(locale: LocaleChoices(region: "EN-de")).region == "en-DE")
        for refused in ["en", "en-VN"] {
            #expect(
                problems(locale: LocaleChoices(region: refused)) == [MachineRequestProblem(.region, .unknownRegion)])
        }
        #expect(WindowsLocales.listed("en-VN") == nil)
    }

    @Test func keyboardsFollowTheMacWithAnASCIIOneFirst() throws {
        #expect(try resolve().keyboards == ["0409:00000409"])
        let russian = HostKeyboardLayout(id: "com.apple.keylayout.Russian", languages: ["ru"], isASCIICapable: false)
        let abc = HostKeyboardLayout(id: "com.apple.keylayout.ABC", languages: ["en"], isASCIICapable: true)
        let french = HostKeyboardLayout(id: "com.apple.keylayout.French", languages: ["fr"], isASCIICapable: true)
        var mac = host("en", nil, "VN")
        mac.keyboards = [abc, russian]
        #expect(try resolve(host: mac).keyboards == ["0409:00000409", "0409:00000419"])
        mac.keyboards = [french, abc]
        #expect(try resolve(host: mac).keyboards == ["0409:0000040C", "0409:00000409"])
        #expect(
            try resolve(host: mac, media: WindowsMediaSamples.german26300).keyboards == [
                "0407:0000040C", "0407:00000409",
            ])
        #expect(
            try resolve(locale: LocaleChoices(keyboards: ["00000419"])).keyboards == ["0409:00000409", "0409:00000419"])
        #expect(try resolve(locale: LocaleChoices(keyboards: ["00000411"])).keyboards == ["0409:00000411"])
        #expect(try resolve(locale: LocaleChoices(keyboards: ["0409:0000040C", "fr"])).keyboards == ["0409:0000040C"])
        mac.keyboards = ["ABC", "French", "German", "Russian", "British", "Dvorak", "Swedish", "Italian", "Spanish"].map
        {
            HostKeyboardLayout(id: "com.apple.keylayout.\($0)", languages: [], isASCIICapable: true)
        }
        #expect(try resolve(host: mac).keyboards.count == 8)
        #expect(try resolve(host: mac, forAgent: true).keyboards == ["0409:00000409"])
        #expect(
            problems(locale: LocaleChoices(keyboards: ["0000FFFF"])) == [
                MachineRequestProblem(.keyboard, .unknownKeyboard("0000FFFF"))
            ])
        #expect(
            problems(
                locale: LocaleChoices(
                    keyboards: Array(repeating: "x", count: 1) + WindowsKeyboards.all.prefix(9).map(\.identifier)))
                == [MachineRequestProblem(.keyboard, .unknownKeyboard("x"))])
        #expect(
            problems(
                locale: LocaleChoices(
                    keyboards: WindowsKeyboards.all.filter(\.isASCIICapable).prefix(9).map(\.identifier)))
                == [MachineRequestProblem(.keyboard, .tooManyKeyboards(maximum: 8))])
    }

    @Test func timeZonesFollowTheMacThroughCLDR() throws {
        #expect(try resolve().timeZone == "SE Asia Standard Time")
        var saigon = vietnam
        saigon.timeZone = "Asia/Saigon"
        #expect(try resolve(host: saigon).timeZone == "SE Asia Standard Time")
        var mars = vietnam
        mars.timeZone = "Mars/Base"
        let unmapped = try resolve(host: mars)
        #expect(unmapped.timeZone == "UTC" && unmapped.timeZoneSource == .unmapped)
        #expect(try resolve(locale: LocaleChoices(timeZone: "Europe/Berlin")).timeZone == "W. Europe Standard Time")
        #expect(
            try resolve(locale: LocaleChoices(timeZone: "w. europe standard time")).timeZone
                == "W. Europe Standard Time")
        #expect(
            problems(locale: LocaleChoices(timeZone: "Mars/Base")) == [
                MachineRequestProblem(.timeZone, .unknownTimeZone)
            ])
        #expect(try resolve().clockOffset(at: .now) == RealTimeClockOffset(seconds: 25200))
    }

    // A file handed again on resume holds the edition at another index, or lacks it.
    @Test func locatesTheSetupInAnotherFile() throws {
        let setup = try resolve(WindowsChoices(edition: "education"))
        let moved = WindowsMedia(
            imageFile: .esd,
            images: [
                WindowsImage(index: 6, editionID: "Professional", build: 26300, revision: 9500, languages: ["en-US"])
            ])
        let located = try #require(setup.located(in: moved))
        #expect(located.imageIndex == 6 && located.build == "26300.9500" && located.edition == "Education")
        #expect(setup.located(in: WindowsMediaSamples.german26300) == nil)
        let homeOnly = WindowsMedia(
            imageFile: .wim, images: [WindowsImage(index: 1, editionID: "Core", build: 26300, languages: ["en-US"])])
        #expect(setup.located(in: homeOnly) == nil)
    }

    @Test func pinsTheSuitesBase() throws {
        let setup = try #require(WindowsSetup.pinned(in: media))
        #expect(setup.edition == "Professional" && setup.imageIndex == 3 && setup.language == "en-US")
        #expect(setup.region == "en-US" && setup.keyboards == ["0409:00000409"] && setup.timeZone == "UTC")
        #expect(setup.clockOffset(at: .now) == RealTimeClockOffset(seconds: 0))
    }
}
