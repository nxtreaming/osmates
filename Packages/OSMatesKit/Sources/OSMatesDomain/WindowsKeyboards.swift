import Foundation

// A Windows keyboard layout by its keyboard identifier (KLID), and whether it types ASCII letters, which signing in
// needs.
public struct WindowsKeyboard: Hashable, Sendable {
    public var identifier: String
    public var name: String
    public var isASCIICapable: Bool

    public init(identifier: String, name: String, isASCIICapable: Bool) {
        self.identifier = identifier
        self.name = name
        self.isASCIICapable = isASCIICapable
    }
}

// The keyboards Windows installs, a Mac's layouts mapped to them, and InputLocale's LANGID:KLID pairs (ADR-0115).
public enum WindowsKeyboards {
    public static let us = "00000409"
    public static let maximumCount = 8

    // Microsoft's "Keyboard identifiers and input method editors for Windows", updated 2024-09-02. Latin layouts, and
    // the Japanese, Korean and Chinese keyboards on a US base, type ASCII; Azerbaijani, Lithuanian IBM and Turkmen,
    // which lack an ASCII letter or digit on a key of its own, count as not.
    public static let all: [WindowsKeyboard] = keyboardTable.split(separator: "\n").map { line in
        let fields = line.split(separator: " ", maxSplits: 2)
        return WindowsKeyboard(identifier: String(fields[0]), name: String(fields[2]), isASCIICapable: fields[1] == "1")
    }

    public static func keyboard(_ identifier: String) -> WindowsKeyboard? {
        byIdentifier[identifier.uppercased()]
    }

    private static let byIdentifier = Dictionary(
        all.map { ($0.identifier, $0) }, uniquingKeysWith: { first, _ in first })

    // The first keyboard, never an input method, of each language's default input profile, from Microsoft's "Default
    // input profiles (input locales) in Windows", updated 2024-09-02.
    public static let byLanguage: [String: String] = pairs(profileTable)

    // Apple's keyboard layouts that have a Windows counterpart; any other maps through its first language.
    public static let appleLayouts: [String: String] = Dictionary(
        pairs(appleTable).map { ("com.apple.keylayout.\($0.key)", $0.value) }, uniquingKeysWith: { first, _ in first })

    public static func identifier(forAppleLayout id: String, languages: [String]) -> String? {
        if let identifier = appleLayouts[id] { return identifier }
        guard let language = languages.first?.split(whereSeparator: { $0 == "-" || $0 == "_" }).first else {
            return nil
        }
        return byLanguage[language.lowercased()]
    }

    // The Mac's enabled layouts in the order HostLocale gives them, mapped, without repeats, at most eight, all under the
    // display language, with US first when the first cannot type ASCII.
    public static func keyboards(for layouts: [HostKeyboardLayout], displayLanguage: String) -> [String] {
        var identifiers: [String] = []
        for layout in layouts {
            guard let identifier = identifier(forAppleLayout: layout.id, languages: layout.languages),
                !identifiers.contains(identifier)
            else { continue }
            identifiers.append(identifier)
        }
        let languageID = WindowsLocales.languageID(of: displayLanguage)
        return usFirst(identifiers.isEmpty ? [us] : identifiers).prefix(maximumCount).map { "\(languageID):\($0)" }
    }

    // KLIDs, LANGID:KLID pairs or language subtags for the language's default keyboard, in the order given.
    public static func parse(_ entries: [String], displayLanguage: String) throws(MachineRequestProblem.Reason)
        -> [String]
    {
        let languageID = WindowsLocales.languageID(of: displayLanguage)
        var pairs: [(languageID: String, keyboard: String)] = []
        for entry in entries.map({ $0.trimmingCharacters(in: .whitespaces) }) where !entry.isEmpty {
            let pair: (String, String)
            let parts = entry.split(separator: ":", omittingEmptySubsequences: false)
            if parts.count == 2, let language = knownLanguageID(String(parts[0])),
                let keyboard = keyboard(String(parts[1]))
            {
                pair = (language, keyboard.identifier)
            } else if let keyboard = keyboard(entry), entry.count == 8 {
                pair = (languageID, keyboard.identifier)
            } else if (2...3).contains(entry.count), entry.allSatisfy({ $0.isASCII && $0.isLetter }),
                let identifier = byLanguage[entry.lowercased()]
            {
                // A language's default keyboard; a region's keyboard differs, and goes by its identifier.
                pair = (languageID, identifier)
            } else {
                throw .unknownKeyboard(entry)
            }
            if !pairs.contains(where: { $0.keyboard == pair.1 }) {
                pairs.append(pair)
            }
        }
        guard !pairs.isEmpty else { throw .unknownKeyboard("") }
        guard pairs.count <= maximumCount else { throw .tooManyKeyboards(maximum: maximumCount) }
        if keyboard(pairs[0].keyboard)?.isASCIICapable == false {
            pairs.removeAll { $0.keyboard == us }
            pairs.insert((languageID, us), at: 0)
            pairs = Array(pairs.prefix(maximumCount))
        }
        return pairs.map { "\($0.languageID):\($0.keyboard)" }
    }

    // An input language as InputLocale takes it: the LCID of a locale [MS-LCID] lists, in upper case.
    static func knownLanguageID(_ text: String) -> String? {
        let upper = text.uppercased()
        guard upper.count == 4, upper.allSatisfy({ $0.isASCII && $0.isHexDigit }),
            let lcid = UInt16(upper, radix: 16), lcid != WindowsLocales.unassigned,
            WindowsLocales.tags.contains(where: { $0.lcid == lcid })
        else { return nil }
        return upper
    }

    // OSMates types the password at the sign-in screen, which starts with the first keyboard.
    static func usFirst(_ identifiers: [String]) -> [String] {
        guard let first = identifiers.first, keyboard(first)?.isASCIICapable == false else { return identifiers }
        return [us] + identifiers.filter { $0 != us }
    }

    // The KLID of a LANGID:KLID pair.
    public static func keyboardIdentifier(of pair: String) -> String {
        String(pair.split(separator: ":").last ?? Substring(pair))
    }

    private static func pairs(_ table: String) -> [String: String] {
        Dictionary(
            table.split(whereSeparator: \.isWhitespace).map { pair in
                let parts = pair.split(separator: ":")
                return (String(parts[0]), String(parts[1]))
            }, uniquingKeysWith: { first, _ in first })
    }

    private static let keyboardTable = """
        00140C00 0 ADLaM
        0000041C 1 Albanian
        00000401 0 Arabic (101)
        00010401 0 Arabic (102)
        00020401 0 Arabic (102) AZERTY
        0000042B 0 Armenian Eastern (Legacy)
        0002042B 0 Armenian Phonetic
        0003042B 0 Armenian Typewriter
        0001042B 0 Armenian Western (Legacy)
        0000044D 0 Assamese - INSCRIPT
        0001042C 0 Azerbaijani (Standard)
        0000082C 0 Azerbaijani Cyrillic
        0000042C 0 Azerbaijani Latin
        00000445 0 Bangla
        00020445 0 Bangla - INSCRIPT
        00010445 0 Bangla - INSCRIPT (Legacy)
        0000046D 0 Bashkir
        00000423 0 Belarusian
        0001080C 1 Belgian (Comma)
        00000813 1 Belgian (Period)
        0000080C 1 Belgian French
        0000201A 0 Bosnian (Cyrillic)
        000B0C00 0 Buginese
        00030402 0 Bulgarian
        00010402 1 Bulgarian (Latin)
        00040402 0 Bulgarian (Phonetic Traditional)
        00020402 0 Bulgarian (Phonetic)
        00000402 0 Bulgarian (Typewriter)
        00001009 1 Canadian French
        00000C0C 1 Canadian French (Legacy)
        00011009 1 Canadian Multilingual Standard
        0000085F 1 Central Atlas Tamazight
        00000492 0 Central Kurdish
        0000045C 0 Cherokee Nation
        0001045C 0 Cherokee Phonetic
        00000804 1 Chinese (Simplified) - US
        00001004 1 Chinese (Simplified, Singapore) - US
        00000404 1 Chinese (Traditional) - US
        00000C04 1 Chinese (Traditional, Hong Kong S.A.R.) - US
        00001404 1 Chinese (Traditional, Macao S.A.R.) - US
        00000405 1 Czech
        00010405 1 Czech (QWERTY)
        00020405 1 Czech Programmers
        00000406 1 Danish
        00000439 0 Devanagari - INSCRIPT
        00000465 0 Divehi Phonetic
        00010465 0 Divehi Typewriter
        00000413 1 Dutch
        00000C51 0 Dzongkha
        00004009 1 English (India)
        00000425 1 Estonian
        00000438 1 Faeroese
        0000040B 1 Finnish
        0001083B 1 Finnish with Sami
        0000040C 1 French
        00120C00 0 Futhark
        00020437 0 Georgian (Ergonomic)
        00000437 0 Georgian (Legacy)
        00030437 0 Georgian (MES)
        00040437 0 Georgian (Old Alphabets)
        00010437 0 Georgian (QWERTY)
        00000407 1 German
        00010407 1 German (IBM)
        000C0C00 0 Gothic
        00000408 0 Greek
        00010408 0 Greek (220)
        00030408 1 Greek (220) Latin
        00020408 0 Greek (319)
        00040408 1 Greek (319) Latin
        00050408 1 Greek Latin
        00060408 0 Greek Polytonic
        0000046F 1 Greenlandic
        00000474 1 Guarani
        00000447 0 Gujarati
        00000468 1 Hausa
        00000475 1 Hawaiian
        0000040D 0 Hebrew
        0002040D 0 Hebrew (Standard)
        00010439 0 Hindi Traditional
        0000040E 1 Hungarian
        0001040E 1 Hungarian 101-key
        0000040F 1 Icelandic
        00000470 1 Igbo
        0000085D 1 Inuktitut - Latin
        0001045D 0 Inuktitut - Naqittaut
        00001809 1 Irish
        00000410 1 Italian
        00010410 1 Italian (142)
        00000411 1 Japanese
        00110C00 0 Javanese
        0000044B 0 Kannada
        0000043F 0 Kazakh
        00000453 0 Khmer
        00010453 0 Khmer (NIDA)
        00000412 1 Korean
        00000440 0 Kyrgyz Cyrillic
        00000454 0 Lao
        0000080A 1 Latin American
        00000426 1 Latvian
        00010426 1 Latvian (QWERTY)
        00020426 1 Latvian (Standard)
        00070C00 0 Lisu (Basic)
        00080C00 0 Lisu (Standard)
        00010427 1 Lithuanian
        00000427 0 Lithuanian IBM
        00020427 1 Lithuanian Standard
        0000046E 1 Luxembourgish
        0000042F 0 Macedonian
        0001042F 0 Macedonian - Standard
        0000044C 0 Malayalam
        0000043A 1 Maltese 47-Key
        0001043A 1 Maltese 48-Key
        00000481 1 Maori
        0000044E 0 Marathi
        00000850 0 Mongolian (Mongolian Script)
        00000450 0 Mongolian Cyrillic
        00010C00 0 Myanmar (Phonetic order)
        00130C00 0 Myanmar (Visual order)
        00001409 1 NZ Aotearoa
        00000461 0 Nepali
        00020C00 0 New Tai Lue
        00000414 1 Norwegian
        0000043B 1 Norwegian with Sami
        00090C00 0 N'Ko
        00000448 0 Odia
        00040C00 0 Ogham
        000D0C00 0 Ol Chiki
        000F0C00 0 Old Italic
        00150C00 0 Osage
        000E0C00 0 Osmanya
        00000463 0 Pashto (Afghanistan)
        00000429 0 Persian
        00050429 0 Persian (Standard)
        000A0C00 0 Phags-pa
        00010415 1 Polish (214)
        00000415 1 Polish (Programmers)
        00000816 1 Portuguese
        00000416 1 Portuguese (Brazil ABNT)
        00010416 1 Portuguese (Brazil ABNT2)
        00000446 0 Punjabi
        00000418 1 Romanian (Legacy)
        00020418 1 Romanian (Programmers)
        00010418 1 Romanian (Standard)
        00000419 0 Russian
        00010419 0 Russian (Typewriter)
        00020419 0 Russian - Mnemonic
        00000485 0 Sakha
        0002083B 1 Sami Extended Finland-Sweden
        0001043B 1 Sami Extended Norway
        00011809 1 Scottish Gaelic
        00000C1A 0 Serbian (Cyrillic)
        0000081A 1 Serbian (Latin)
        0000046C 1 Sesotho sa Leboa
        00000432 1 Setswana
        0000045B 0 Sinhala
        0001045B 0 Sinhala - Wij 9
        0000041B 1 Slovak
        0001041B 1 Slovak (QWERTY)
        00000424 1 Slovenian
        00100C00 0 Sora
        0001042E 1 Sorbian Extended
        0002042E 1 Sorbian Standard
        0000042E 1 Sorbian Standard (Legacy)
        0000040A 1 Spanish
        0001040A 1 Spanish Variation
        0000041A 1 Standard
        0000041D 1 Swedish
        0000083B 1 Swedish with Sami
        0000100C 1 Swiss French
        00000807 1 Swiss German
        0000045A 0 Syriac
        0001045A 0 Syriac Phonetic
        00030C00 0 Tai Le
        00000428 0 Tajik
        00000449 0 Tamil
        00020449 0 Tamil 99
        00030449 0 Tamil Anjal
        00010444 0 Tatar
        00000444 0 Tatar (Legacy)
        0000044A 0 Telugu
        0000041E 0 Thai Kedmanee
        0002041E 0 Thai Kedmanee (non-ShiftLock)
        0001041E 0 Thai Pattachote
        0003041E 0 Thai Pattachote (non-ShiftLock)
        00000451 0 Tibetan (PRC)
        00010451 0 Tibetan (PRC) - Updated
        0000105F 0 Tifinagh (Basic)
        0001105F 0 Tifinagh (Extended)
        00010850 0 Traditional Mongolian (Standard)
        0001041F 1 Turkish F
        0000041F 1 Turkish Q
        00000442 0 Turkmen
        00000409 1 US
        00050409 1 US English Table for IBM Arabic 238_L
        00000422 0 Ukrainian
        00020422 0 Ukrainian (Enhanced)
        00000809 1 United Kingdom
        00000452 1 United Kingdom Extended
        00010409 1 United States-Dvorak
        00030409 1 United States-Dvorak for left hand
        00040409 1 United States-Dvorak for right hand
        00020409 1 United States-International
        00000420 0 Urdu
        00010480 0 Uyghur
        00000480 0 Uyghur (Legacy)
        00000843 0 Uzbek Cyrillic
        0000042A 1 Vietnamese
        00000488 1 Wolof
        0000046A 1 Yoruba
        """

    private static let profileTable = """
        af:00000409 ar:00000401 arn:0000080A as:0000044D az:0000042C ba:0000046D be:00000423 bg:00030402 bn:00000445
        bo:00010451 br:0000040C bs:0000041A ca:0000040A chr:0000045C co:0000040C cs:00000405 cy:00000452 da:00000406
        de:00000407 dsb:0002042E dv:00000465 dz:00000C51 el:00000408 en:00000409 es:0000040A et:00000425 eu:0000040A
        fa:00000429 ff:00000488 fi:0000040B fil:00000409 fo:00000406 fr:0000040C fy:00020409 ga:00001809 gd:00011809
        gl:0000040A gn:00000474 gsw:0000040C gu:00000447 ha:00000468 haw:00000475 he:0002040D hi:00010439 hr:0000041A
        hsb:0002042E hu:0000040E hy:0002042B id:00000409 ig:00000470 is:0000040F it:00000410 iu:0000085D jv:00000409
        ka:00010437 kk:0000043F kl:00000406 km:00000453 kn:0000044B kok:00000439 ku:00000492 ky:00000440 lb:0000046E
        lo:00000454 lt:00010427 lv:00020426 mg:0000040C mi:00000481 mk:0001042F ml:0000044C mn:00000450 moh:00000409
        mr:0000044E ms:00000409 mt:0000043A my:00130C00 nb:00000414 ne:00000461 nl:00020409 nn:00000414 nqo:00090C00
        nso:0000046C oc:0000040C om:00000409 or:00000448 pa:00000446 pap:00000409 pl:00000415 ps:00000463 pt:00000416
        quc:0000080A quz:0000080A rm:00000807 ro:00010418 ru:00000419 rw:00000409 sa:00000439 sah:00000485 sd:00000420
        se:0000043B si:0000045B sk:0000041B sl:00000424 sma:0000083B smj:0000083B smn:0001083B sms:0001083B so:00000409
        sq:0000041C sr:0000081A st:00000409 sv:0000041D sw:00000409 syr:0000045A ta:00020449 te:0000044A tg:00000428
        th:0000041E tk:00000442 tn:00000432 tr:0000041F ts:00000409 tt:00010444 tzm:0000085F ug:00010480 uk:00020422
        ur:00000420 uz:00000409 vi:0000042A wo:00000488 xh:00000409 yo:0000046A zgh:0000105F zu:00000409
        """

    private static let appleTable = """
        2SetHangul:00000412 ABC:00000409 ABC-AZERTY:0000040C ABC-India:00004009 ABC-QWERTZ:00000407 Albanian:0000041C
        Arabic:00000401 Arabic-AZERTY:00020401 ArabicPC:00000401 Armenian-HMQWERTY:0002042B
        Armenian-WesternQWERTY:0001042B Assamese:0000044D Australian:00000409 Austrian:00000407 Azeri:0000042C
        Bangla:00020445 Belgian:0000080C Brazilian:00000416 Brazilian-ABNT2:00010416 Brazilian-Pro:00000416
        British:00000809 British-PC:00000809 Bulgarian:00030402 Bulgarian-Phonetic:00020402 Byelorussian:00000423
        Canadian:00000409 Canadian-CSA:00011009 CanadianFrench-PC:00001009 Cherokee-Nation:0000045C
        Cherokee-QWERTY:0001045C Croatian:0000041A Croatian-PC:0000041A Czech:00000405 Czech-QWERTY:00010405
        Danish:00000406 Devanagari:00000439 Dhivehi-QWERTY:00000465 Dutch:00020409 Dvorak:00010409 Dvorak-Left:00030409
        DVORAK-QWERTYCMD:00010409 Dvorak-Right:00040409 Dzongkha:00000C51 Estonian:00000425 Faroese:00000438
        Finnish:0000040B FinnishExtended:0000040B FinnishSami-PC:0001083B French:0000040C French-numerical:0000040C
        French-PC:0000040C Georgian-QWERTY:00010437 German:00000407 German-DIN-2137:00000407 Greek:00000408
        GreekPolytonic:00060408 Guarani:00000474 Gujarati:00000447 Gurmukhi:00000446 Hausa:00000468 Hawaiian:00000475
        Hebrew:0002040D Hebrew-PC:0000040D Hungarian:0000040E Hungarian-QWERTY:0001040E Icelandic:0000040F Igbo:00000470
        Irish:00001809 IrishExtended:00001809 Italian:00000410 Italian-Pro:00000410 KANA:00000411 Kannada:0000044B
        Kazakh:0000043F Khmer:00000453 Kurdish-Sorani:00000492 Kyrgyz-Cyrillic:00000440 Lao:00000454
        LatinAmerican:0000080A Latvian:00010426 Lithuanian:00010427 Lithuanian-LST1582:00020427 Macedonian:0001042F
        Malayalam:0000044C Maltese:0000043A Maori:00000481 Marathi:0000044E Mongolian-Cyrillic:00000450 Nepali:00000461
        NewZealand:00001409 NKo:00090C00 NorthernSami:0000043B Norwegian:00000414 NorwegianExtended:00000414
        NorwegianSami-PC:0000043B Oriya:00000448 Osage-QWERTY:00150C00 Persian:00000429 Persian-ISIRI2901:00050429
        Polish:00010415 PolishPro:00000415 Portuguese:00000816 Romanian:00000418 Romanian-Standard:00010418
        Russian:00000419 Russian-Phonetic:00020419 RussianWin:00000419 Sami-PC:0000043B Serbian:00000C1A
        Serbian-Latin:0000081A Sinhala:0000045B Slovak:0000041B Slovak-QWERTY:0001041B Slovenian:00000424
        Slovenian-QWERTZ:00000424 Spanish:0000040A Spanish-ISO:0000040A Swedish:0000041D Swedish-Pro:0000041D
        SwedishSami-PC:0000083B SwissFrench:0000100C SwissGerman:00000807 Syriac-Arabic:0000045A Syriac-QWERTY:0001045A
        Tajik-Cyrillic:00000428 Tamil99:00020449 Telugu:0000044A Thai:0000041E Thai-PattaChote:0001041E
        Tibetan-QWERTY:00000451 Turkish:0001041F Turkish-QWERTY:0000041F Turkish-QWERTY-PC:0000041F
        Turkish-Standard:0001041F Turkmen:00000442 Ukrainian:00000422 Ukrainian-PC:00020422 Urdu:00000420 US:00000409
        USExtended:00000409 USInternational-PC:00020409 Uyghur:00010480 Uzbek-Cyrillic:00000843 Vietnamese:0000042A
        Welsh:00000452 Yakut:00000485 Yoruba:0000046A
        """
}
