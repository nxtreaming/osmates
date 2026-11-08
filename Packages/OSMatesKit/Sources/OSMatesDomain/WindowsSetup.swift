import Foundation

// What a request asks of a new Windows machine beside its locale; nil takes what the media gives (ADR-0115).
public struct WindowsChoices: Codable, Hashable, Sendable {
    // An EDITIONID or a short name, such as "education".
    public var edition: String?

    public init(edition: String? = nil) {
        self.edition = edition
    }

    public var isEmpty: Bool {
        self == WindowsChoices()
    }

    // The suite's base: the same on any Mac (ADR-0055).
    public static let pinned = WindowsChoices(edition: WindowsEdition.defaultEditionID)
    public static let pinnedLocale = LocaleChoices(
        region: "en-US", keyboards: [WindowsKeyboards.us], timeZone: WindowsTimeZones.utc)
}

// What Windows installs, resolved once when the creation begins and recorded, so that a resume installs the same and
// vm info and the worker know it (ADR-0115).
public struct WindowsSetup: Codable, Hashable, Sendable {
    public enum RegionSource: String, Codable, Hashable, Sendable, CaseIterable {
        case chosen
        // The Mac's own locale, which Windows lists.
        case macLocale
        // The main language of the Mac's region, as Windows lacks the Mac's locale.
        case macRegion
        case displayLanguage
    }

    public enum KeyboardSource: String, Codable, Hashable, Sendable, CaseIterable {
        case chosen, mac
        // An agent's key names are US positions (ADR-0077).
        case agent
    }

    public enum TimeZoneSource: String, Codable, Hashable, Sendable, CaseIterable {
        case chosen, mac
        // CLDR maps no Windows zone to the Mac's.
        case unmapped
    }

    // The image Setup installs, by its index and EDITIONID.
    public var imageIndex: Int
    public var imageEditionID: String
    // The edition chosen; another than the image's when the first logon upgrades it.
    public var edition: String
    public var upgradeKey: String?
    // The person's product key, which the Keychain holds, installs it instead of the setup key.
    public var usesProductKey: Bool
    // BUILD.SPBUILD.
    public var build: String?
    public var language: String
    public var region: String
    public var regionSource: RegionSource
    // LANGID:KLID pairs, the first being Windows' default keyboard.
    public var keyboards: [String]
    public var keyboardSource: KeyboardSource
    // A Windows time zone ID.
    public var timeZone: String
    public var timeZoneSource: TimeZoneSource

    public init(
        imageIndex: Int, imageEditionID: String, edition: String, upgradeKey: String? = nil,
        usesProductKey: Bool = false, build: String? = nil, language: String, region: String,
        regionSource: RegionSource = .chosen, keyboards: [String], keyboardSource: KeyboardSource = .chosen,
        timeZone: String, timeZoneSource: TimeZoneSource = .chosen
    ) {
        self.imageIndex = imageIndex
        self.imageEditionID = imageEditionID
        self.edition = edition
        self.upgradeKey = upgradeKey
        self.usesProductKey = usesProductKey
        self.build = build
        self.language = language
        self.region = region
        self.regionSource = regionSource
        self.keyboards = keyboards
        self.keyboardSource = keyboardSource
        self.timeZone = timeZone
        self.timeZoneSource = timeZoneSource
    }

    public var editionName: String { WindowsEdition.name(of: edition) }
    public var isUpgrade: Bool { upgradeKey != nil }
    // Microsoft's KMS client setup key for the image, unless the person's key installs it.
    public var setupKey: String? { usesProductKey ? nil : WindowsEdition.setupKeys[imageEditionID] }
    // The KLID of Windows' default keyboard, which its sign-in screen starts with.
    public var firstKeyboard: String {
        keyboards.first.map(WindowsKeyboards.keyboardIdentifier(of:)) ?? WindowsKeyboards.us
    }

    // The display language first, then the keyboards' other input languages in order, each with its own keyboards.
    public var languageList: [(tag: String, keyboards: [String])] {
        var languageIDs = [WindowsLocales.languageID(of: language)]
        var list: [(tag: String, keyboards: [String])] = [(language, [])]
        for pair in keyboards {
            let languageID = String(pair.prefix { $0 != ":" }).uppercased()
            if let index = languageIDs.firstIndex(of: languageID) {
                list[index].keyboards.append(pair)
            } else if let tag = WindowsLocales.tag(ofLanguageID: languageID) {
                languageIDs.append(languageID)
                list.append((tag, [pair]))
            } else {
                list[0].keyboards.append(pair)
            }
        }
        return list
    }

    // With `requiringKey` false, an edition only the person's key installs resolves as if they gave one: the
    // creator's defaults before they did. `locale` holds one display language, a region format, keyboards and a zone.
    public static func resolve(
        _ choices: WindowsChoices, locale: LocaleChoices = LocaleChoices(), productKey: String?, media: WindowsMedia,
        host: HostLocale, forAgent: Bool, requiringKey: Bool = true
    ) throws(WindowsChoiceProblems) -> WindowsSetup {
        var problems: [MachineRequestProblem] = []
        let available = WindowsEdition.choices(in: media)
        var edition: WindowsEditionChoice?
        if let asked = choices.edition {
            edition = WindowsEdition.editionID(matching: asked).flatMap { id in available.first { $0.editionID == id } }
            if edition == nil {
                problems.append(MachineRequestProblem(.edition, .editionNotOnMedia(available: available.map(\.name))))
            }
        } else {
            edition =
                available.first { $0.editionID == WindowsEdition.defaultEditionID }
                ?? available.first { !$0.needsProductKey } ?? available.first
        }
        var key: String?
        if let productKey {
            key = WindowsProductKey.normalized(productKey)
            if key == nil {
                problems.append(MachineRequestProblem(.productKey, .productKeyMalformed))
            } else if edition?.isUpgrade == true {
                problems.append(MachineRequestProblem(.productKey, .productKeyForUpgrade))
            }
        } else if edition?.needsProductKey == true, requiringKey {
            problems.append(MachineRequestProblem(.productKey, .productKeyRequired))
        }
        let image = edition.flatMap { choice in media.installable.first { $0.index == choice.image } }
        var language = image?.language ?? "en-US"
        if let languages = locale.languages, languages.count > 1 {
            problems.append(MachineRequestProblem(.language, .oneDisplayLanguage))
        } else if let asked = locale.languages?.first, let image {
            if let found = image.languages.first(where: { $0.caseInsensitiveCompare(asked) == .orderedSame }) {
                language = found
            } else {
                problems.append(MachineRequestProblem(.language, .languageNotOnMedia(available: image.languages)))
            }
        }
        var region: (tag: String, source: RegionSource)
        if let asked = locale.region {
            region = (WindowsLocales.listed(asked) ?? asked, .chosen)
            if WindowsLocales.listed(asked) == nil {
                problems.append(MachineRequestProblem(.region, .unknownRegion))
            }
        } else {
            region = WindowsLocales.regionFormat(
                language: host.language, script: host.script, region: host.region, displayLanguage: language)
        }
        var keyboards: (pairs: [String], source: KeyboardSource)
        if let asked = locale.keyboards {
            do {
                keyboards = (try WindowsKeyboards.parse(asked, displayLanguage: language), .chosen)
            } catch {
                problems.append(MachineRequestProblem(.keyboard, error))
                keyboards = ([], .chosen)
            }
        } else if forAgent {
            keyboards = (["\(WindowsLocales.languageID(of: language)):\(WindowsKeyboards.us)"], .agent)
        } else {
            keyboards = (WindowsKeyboards.keyboards(for: host.keyboards, displayLanguage: language), .mac)
        }
        var timeZone: (id: String, source: TimeZoneSource)
        if let asked = locale.timeZone {
            let found = WindowsTimeZones.windowsID(matching: asked) ?? WindowsTimeZones.windowsID(forIANA: asked)
            timeZone = (found ?? asked, .chosen)
            if found == nil {
                problems.append(MachineRequestProblem(.timeZone, .unknownTimeZone))
            }
        } else if let mapped = WindowsTimeZones.windowsID(forIANA: host.timeZone) {
            timeZone = (mapped, .mac)
        } else {
            timeZone = (WindowsTimeZones.utc, .unmapped)
        }
        guard problems.isEmpty, let edition, let image else { throw WindowsChoiceProblems(problems: problems) }
        return WindowsSetup(
            imageIndex: image.index, imageEditionID: image.editionID, edition: edition.editionID,
            upgradeKey: edition.upgradeKey, usesProductKey: key != nil || edition.needsProductKey, build: image.version,
            language: language,
            region: region.tag, regionSource: region.source, keyboards: keyboards.pairs,
            keyboardSource: keyboards.source, timeZone: timeZone.id, timeZoneSource: timeZone.source)
    }

    // The same setup in a file handed again: its image found by EDITIONID, holding the language; nil when the file
    // lacks either.
    public func located(in media: WindowsMedia) -> WindowsSetup? {
        guard
            let image = media.installable.first(where: {
                $0.editionID == imageEditionID
                    && $0.languages.contains { $0.caseInsensitiveCompare(language) == .orderedSame }
            })
        else { return nil }
        var located = self
        located.imageIndex = image.index
        located.build = image.version
        return located
    }

    // The suite base's: Pro, the image's language, en-US, the US keyboard and UTC, whatever the Mac is.
    public static func pinned(in media: WindowsMedia) -> WindowsSetup? {
        try? resolve(
            .pinned, locale: WindowsChoices.pinnedLocale, productKey: nil, media: media, host: .anywhere,
            forAgent: false
        )
    }

    // The offset of the zone's local time from UTC at `date`, daylight saving included, which a new machine's clock
    // starts at (ADR-0065).
    public func clockOffset(at date: Date) -> RealTimeClockOffset? {
        guard let zone = WindowsTimeZones.zones[timeZone].flatMap(TimeZone.init(identifier:)) else { return nil }
        return RealTimeClockOffset(zoneOffset: zone.secondsFromGMT(for: date))
    }
}

public struct WindowsChoiceProblems: Error, Hashable, Sendable {
    public var problems: [MachineRequestProblem]

    public init(problems: [MachineRequestProblem]) {
        self.problems = problems
    }
}

// A Windows product key: five groups of five letters or digits.
public enum WindowsProductKey {
    public static func normalized(_ text: String) -> String? {
        let key = text.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let groups = key.split(separator: "-", omittingEmptySubsequences: false)
        guard groups.count == 5,
            groups.allSatisfy({ $0.count == 5 && $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) } })
        else { return nil }
        return key
    }
}
