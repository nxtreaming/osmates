import Foundation

// What a new macOS machine's set-up sets: resolved once when its creation begins, from the request and the person's
// Mac, and kept by the machine with what the guest did not take (ADR-0125).
public struct MacOSLocale: Codable, Hashable, Sendable {
    // BCP 47 tags, the first being the UI's.
    public var languages: [String]
    // An ISO 3166 code or a UN M.49 area, such as GB or 150.
    public var region: String
    public var timeZone: String
    // The first is selected.
    public var keyboardLayouts: [String]
    // languagesetup's code for the login window's language: the first language when macOS ships it, else its code.
    public var systemLanguage: String
    // What the guest's set-up did not set; nil until it ran.
    public var notSet: NotSet?

    public struct NotSet: Codable, Hashable, Sendable {
        public var timeZone: String?
        public var systemLanguage: String?
        public var keyboardLayouts: [String]

        public init(timeZone: String? = nil, systemLanguage: String? = nil, keyboardLayouts: [String] = []) {
            self.timeZone = timeZone
            self.systemLanguage = systemLanguage
            self.keyboardLayouts = keyboardLayouts
        }

        public var isEmpty: Bool {
            timeZone == nil && systemLanguage == nil && keyboardLayouts.isEmpty
        }
    }

    public init(
        languages: [String], region: String, timeZone: String, keyboardLayouts: [String], systemLanguage: String,
        notSet: NotSet? = nil
    ) {
        self.languages = languages
        self.region = region
        self.timeZone = timeZone
        self.keyboardLayouts = keyboardLayouts
        self.systemLanguage = systemLanguage
        self.notSet = notSet
    }

    public static let maximumLanguages = 16
    public static let maximumKeyboards = HostKeyboardLayout.maximumCount
    public static let us = "com.apple.keylayout.US"
    public static let abc = HostKeyboardLayout.abc.id

    // What a guest says it did not set, kept only where it names a value sent: anything else is the guest's own text.
    public func notSet(among reported: NotSet) -> NotSet {
        NotSet(
            timeZone: reported.timeZone == timeZone ? timeZone : nil,
            systemLanguage: reported.systemLanguage == systemLanguage ? systemLanguage : nil,
            keyboardLayouts: keyboardLayouts.filter(reported.keyboardLayouts.contains))
    }

    // The layouts the guest took; without one, it keeps provisioning's U.S. or ABC.
    public var takenKeyboardLayouts: [String] {
        keyboardLayouts.filter { !(notSet?.keyboardLayouts.contains($0) ?? false) }
    }

    // AppleLocale as macOS composes it from the first language and the region, in ICU's form: en_GB for en-US in GB.
    public var locale: String {
        Self.locale(language: languages.first ?? "en", region: region)
    }

    public static func locale(language: String, region: String) -> String {
        let language = Locale.Language.Components(identifier: language)
        let components = Locale.Components(
            languageCode: language.languageCode, script: language.script, languageRegion: Locale.Region(region))
        return Locale(components: components).identifier(.icu)
    }

    // The values for a request: what it gives, checked, else the Mac's; an agent's machine gets the U.S. layout alone,
    // as its key names are positions on a U.S. keyboard (ADR-0054 point 4). Without `installed`, layouts are checked by
    // their shape only.
    public static func resolve(
        _ choices: LocaleChoices?, host: HostLocale, installed: [HostKeyboardLayout]?, forAgent: Bool,
        systemLanguages: [Locale.Language] = Locale.Language.systemLanguages
    ) throws(MacOSLocaleProblems) -> MacOSLocale {
        let choices = choices ?? LocaleChoices()
        var problems: [MachineRequestProblem] = []

        var languages = host.preferredLanguages.isEmpty ? [host.language ?? "en"] : host.preferredLanguages
        if let given = choices.languages {
            do {
                languages = try Self.languages(given)
            } catch {
                problems.append(MachineRequestProblem(.language, error))
            }
        }
        languages = Array(languages.prefix(maximumLanguages))

        var region = host.region ?? "US"
        if let given = choices.region {
            if let found = Self.region(given) {
                region = found
            } else {
                problems.append(MachineRequestProblem(.region, .unknownMacRegion(given)))
            }
        }

        var timeZone = host.timeZone
        if let given = choices.timeZone {
            if let found = Self.timeZone(given) {
                timeZone = found
            } else {
                problems.append(MachineRequestProblem(.timeZone, .unknownMacTimeZone(given)))
            }
        }

        var layouts: [String]
        if let given = choices.keyboards {
            do {
                layouts = try Self.keyboardLayouts(given, installed: installed)
            } catch {
                problems.append(MachineRequestProblem(.keyboard, error))
                layouts = []
            }
        } else if forAgent {
            layouts = [us]
        } else {
            layouts = HostKeyboardLayout.forNewMachines(host.keyboards, current: nil).map(\.id)
        }
        // The Input menu keeps a Latin layout, which the login window and agents' key names need, within the 8 the agent
        // takes: given layouts leave it room, the Mac's give up their last.
        if let installed, !layouts.isEmpty,
            !layouts.contains(where: { id in installed.first { $0.id == id }?.isASCIICapable == true })
        {
            if layouts.count == maximumKeyboards, choices.keyboards != nil {
                problems.append(MachineRequestProblem(.keyboard, .keyboardsNeedLatin(maximum: maximumKeyboards - 1)))
            }
            layouts = Array(layouts.prefix(maximumKeyboards - 1)) + [abc]
        }

        guard problems.isEmpty else { throw MacOSLocaleProblems(problems: problems) }
        return MacOSLocale(
            languages: languages, region: region, timeZone: timeZone, keyboardLayouts: layouts,
            systemLanguage: systemLanguage(for: languages, among: systemLanguages))
    }

    // 1 to 16 tags whose language ISO 639 lists, in BCP 47's canonical form.
    static func languages(_ given: [String]) throws(MachineRequestProblem.Reason) -> [String] {
        let tags = given.filter { !$0.isEmpty }
        guard !tags.isEmpty else { throw .unknownLanguage("") }
        guard tags.count <= maximumLanguages else { throw .tooManyLanguages(maximum: maximumLanguages) }
        let known = Set(Locale.LanguageCode.isoLanguageCodes.map(\.identifier))
        var languages: [String] = []
        for tag in tags {
            let canonical = Locale.canonicalLanguageIdentifier(from: tag)
            guard canonical.utf8.count <= 35, canonical.wholeMatch(of: /[A-Za-z0-9]+(-[A-Za-z0-9]+)*/) != nil,
                let code = Locale.Language.Components(identifier: canonical).languageCode?.identifier,
                known.contains(code)
            else { throw .unknownLanguage(tag) }
            if !languages.contains(canonical) {
                languages.append(canonical)
            }
        }
        return languages
    }

    // A code Locale.Region lists, or a locale such as de_DE or en-DE, whose region counts.
    static func region(_ given: String) -> String? {
        let known = Set(Locale.Region.isoRegions.map(\.identifier))
        let code = given.trimmingCharacters(in: .whitespaces).uppercased()
        if known.contains(code) { return code }
        guard given.contains(where: { $0 == "_" || $0 == "-" }),
            let region = Locale(identifier: given).region?.identifier, known.contains(region)
        else { return nil }
        return region
    }

    static func timeZone(_ given: String) -> String? {
        TimeZone.knownTimeZoneIdentifiers.first { $0.caseInsensitiveCompare(given) == .orderedSame }
    }

    // Apple's layouts by their ID or the part after com.apple.keylayout., found among the Mac's installed ones.
    static func keyboardLayouts(_ given: [String], installed: [HostKeyboardLayout]?) throws(MachineRequestProblem
        .Reason) -> [String]
    {
        let entries = given.filter { !$0.isEmpty }
        guard !entries.isEmpty else { throw .unknownMacKeyboard("", .notInstalled) }
        guard entries.count <= maximumKeyboards else { throw .tooManyKeyboards(maximum: maximumKeyboards) }
        var layouts: [String] = []
        for entry in entries {
            let id = entry.contains(".") ? entry : HostKeyboardLayout.applePrefix + entry
            guard id.hasPrefix(HostKeyboardLayout.applePrefix) else {
                let kind: MachineRequestProblem.MacKeyboardRefusal =
                    id.localizedCaseInsensitiveContains("inputmethod") || id.contains(".inputmode")
                    ? .inputMethod : .otherVendor
                throw .unknownMacKeyboard(entry, kind)
            }
            var found = id
            if let installed {
                guard let layout = installed.first(where: { $0.id.caseInsensitiveCompare(id) == .orderedSame }) else {
                    throw .unknownMacKeyboard(entry, .notInstalled)
                }
                found = layout.id
            } else if !MacKeyMap.isLayoutID(id) {
                throw .unknownMacKeyboard(entry, .notInstalled)
            }
            if !layouts.contains(found) {
                layouts.append(found)
            }
        }
        return layouts
    }

    // The language macOS shows its menus in for these preferences, as the account's apps resolve theirs: the whole list
    // and CLDR's parents count, so es-MX gives es-419 and en-VN gives en.
    public static func systemLanguage(for languages: [String], among system: [Locale.Language]) -> String {
        guard !languages.isEmpty else { return "en" }
        return Bundle.preferredLocalizations(from: system.map(\.minimalIdentifier), forPreferences: languages).first
            ?? "en"
    }

    // What `vm info` and the machine's detail say of it.
    public var summary: String {
        var text =
            "Set up with languages \(languages.joined(separator: ", ")), region \(locale), time zone \(timeZone), "
            + "keyboard \(keyboardLayouts.joined(separator: ", "))"
        if let notSet, !notSet.isEmpty {
            var parts: [String] = []
            if let zone = notSet.timeZone { parts.append("time zone \(zone)") }
            if let language = notSet.systemLanguage { parts.append("login window language \(language)") }
            if !notSet.keyboardLayouts.isEmpty {
                parts.append("keyboard \(notSet.keyboardLayouts.joined(separator: ", "))")
            }
            text += "; the guest did not take \(parts.joined(separator: ", "))"
        }
        return text + "."
    }
}

public struct MacOSLocaleProblems: Error, Hashable, Sendable {
    public var problems: [MachineRequestProblem]

    public init(problems: [MachineRequestProblem]) {
        self.problems = problems
    }
}
