import Foundation

// A Linux machine's keyboard layouts as xkeyboard-config names them, `fr` or `us(dvorak)`, which cloud-init's keyboard
// module and localectl take. A Mac layout maps the way Windows' does, to its Windows keyboard, and that keyboard to
// its xkeyboard-config layout, so the Mac's layouts go through one mapping (ADR-0165).
public enum LinuxKeyboards {
    public static let us = "us"
    // X11 keeps at most four groups.
    public static let maximumCount = 4
    // What Debian's keyboard-configuration sets for more than one layout; Ubuntu's installer takes it without `grp:`.
    public static let switchToggle = "alt_shift_toggle"
    public static let switchOption = "grp:" + switchToggle

    // Each Windows keyboard OSMates maps a Mac layout or a language to, with the xkeyboard-config layout of the same
    // name or kind, from xkeyboard-config's rules/base.xml; a keyboard without one is left out.
    public static let byWindowsKeyboard: [String: String] = Dictionary(
        windowsTable.split(whereSeparator: \.isWhitespace).map { pair in
            let parts = pair.split(separator: ":", maxSplits: 1)
            return (String(parts[0]), String(parts[1]))
        }, uniquingKeysWith: { first, _ in first })

    // Every layout OSMates sets, by the name of the first Windows keyboard that maps to it.
    public static let all: [(layout: String, name: String)] = {
        var seen: [String: String] = [:]
        for (identifier, layout) in byWindowsKeyboard.sorted(by: { $0.key < $1.key }) where seen[layout] == nil {
            seen[layout] = WindowsKeyboards.keyboard(identifier)?.name ?? layout
        }
        return seen.map { (layout: $0.key, name: $0.value) }.sorted {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }()

    private static let names = Dictionary(all.map { ($0.layout, $0.name) }, uniquingKeysWith: { first, _ in first })

    public static func name(of layout: String) -> String? {
        names[layout]
    }

    public static func isKnown(_ layout: String) -> Bool {
        names[layout] != nil
    }

    // Whether its letters and digits type ASCII, as the Windows keyboards that map to it do.
    public static func isASCIICapable(_ layout: String) -> Bool {
        byWindowsKeyboard.contains { $0.value == layout && WindowsKeyboards.keyboard($0.key)?.isASCIICapable == true }
    }

    public static func layout(forAppleLayout id: String, languages: [String]) -> String? {
        WindowsKeyboards.identifier(forAppleLayout: id, languages: languages).flatMap { byWindowsKeyboard[$0] }
    }

    // The Mac's layouts in the order HostLocale gives them, mapped, without repeats, at most four, with US first when
    // the first cannot type ASCII; US when none maps.
    public static func keyboards(for layouts: [HostKeyboardLayout]) -> [String] {
        var mapped: [String] = []
        for layout in layouts {
            guard let found = self.layout(forAppleLayout: layout.id, languages: layout.languages),
                !mapped.contains(found)
            else { continue }
            mapped.append(found)
        }
        return Array(usFirst(mapped.isEmpty ? [us] : mapped).prefix(maximumCount))
    }

    // xkeyboard-config names OSMates maps to, or Apple layout IDs mapped as the Mac's are, in the order given.
    public static func parse(_ entries: [String]) throws(MachineRequestProblem.Reason) -> [String] {
        var layouts: [String] = []
        for entry in entries.map({ $0.trimmingCharacters(in: .whitespaces) }) where !entry.isEmpty {
            let found: String?
            if entry.hasPrefix(HostKeyboardLayout.applePrefix) {
                found = layout(forAppleLayout: entry, languages: [])
            } else {
                found = isKnown(entry) ? entry : nil
            }
            guard let found else { throw .unknownLinuxKeyboard(entry) }
            if !layouts.contains(found) {
                layouts.append(found)
            }
        }
        guard !layouts.isEmpty else { throw .unknownLinuxKeyboard("") }
        guard layouts.count <= maximumCount else { throw .tooManyKeyboards(maximum: maximumCount) }
        let ordered = usFirst(layouts)
        guard ordered.count <= maximumCount else { throw .linuxKeyboardsNeedUS(maximum: maximumCount - 1) }
        return ordered
    }

    // OSMates types only on the console and sign-in prompts' first layout, which a login name in ASCII needs.
    static func usFirst(_ layouts: [String]) -> [String] {
        guard let first = layouts.first, !isASCIICapable(first) else { return layouts }
        return [us] + layouts.filter { $0 != us }
    }

    // `us(dvorak)` as its layout and variant.
    public static func parts(of layout: String) -> (layout: String, variant: String) {
        guard let open = layout.firstIndex(of: "("), layout.hasSuffix(")") else { return (layout, "") }
        return (
            String(layout[..<open]), String(layout[layout.index(after: open)..<layout.index(before: layout.endIndex)])
        )
    }

    // cloud-init's keyboard settings: comma-separated layouts and variants, and the switch between them.
    public static func cloudConfig(_ layouts: [String]) -> [(String, String)] {
        let parts = layouts.map(parts(of:))
        var settings = [("layout", parts.map(\.layout).joined(separator: ","))]
        if parts.contains(where: { !$0.variant.isEmpty }) {
            settings.append(("variant", parts.map(\.variant).joined(separator: ",")))
        }
        if layouts.count > 1 {
            settings.append(("options", switchOption))
        }
        return settings
    }

    // Ubuntu's installer's keyboard section: the same layouts and variants, and the switch as its `toggle` (ADR-0173).
    public static func autoinstall(_ layouts: [String]) -> [(String, String)] {
        cloudConfig(layouts).map { key, value in key == "options" ? ("toggle", switchToggle) : (key, value) }
    }

    // Anaconda's keyboard layouts, as its kickstart documents them: `us` or `us (dvorak)` (ADR-0173).
    public static func kickstart(_ layouts: [String]) -> [String] {
        layouts.map(parts(of:)).map { $0.variant.isEmpty ? $0.layout : "\($0.layout) (\($0.variant))" }
    }

    // The key at the US position that gives v on the layout, which OSMates presses with Control to paste; the guest's
    // layouts as `vm info` shows them, `us,tr(f)`, go by their first. GTK and Qt match a shortcut by its letter on a
    // Latin layout, so the V key would be Control+K on Dvorak.
    public static func pasteKey(for layouts: String) -> Key {
        let first = String(layouts.prefix { $0 != "," })
        return movedV[first] ?? .v
    }

    // From xkeyboard-config's symbols/us and symbols/tr: the layouts OSMates maps to that move v off its US key.
    private static let movedV: [String: Key] = ["us(dvorak)": .period, "us(dvorak-r)": .comma, "tr(f)": .c]

    private static let windowsTable = """
        00000401:ara 00000405:cz 00000406:dk 00000407:de 00000408:gr 00000409:us 0000040A:es 0000040B:fi 0000040C:fr
        0000040D:il 0000040E:hu 0000040F:is 00000410:it 00000411:jp 00000412:kr 00000414:no 00000415:pl 00000416:br
        00000418:ro(winkeys) 00000419:ru 0000041A:hr 0000041B:sk 0000041C:al 0000041D:se 0000041E:th 0000041F:tr
        00000420:pk 00000422:ua(winkeys) 00000423:by 00000424:si 00000425:ee 00000428:tj 00000429:ir 0000042A:vn
        0000042C:az 00000432:bw 00000438:fo 00000439:in 0000043A:mt 0000043B:no(smi) 0000043F:kz 00000440:kg
        00000442:tm 00000445:in(ben) 00000446:in(guru) 00000447:in(guj) 00000448:in(ori) 0000044A:in(tel)
        0000044B:in(kan) 0000044C:in(mal) 0000044E:in(marathi) 00000450:mn 00000451:cn(tib) 00000452:gb(extd)
        00000453:kh 00000454:la 0000045A:sy(syc) 0000045B:lk 0000045C:us(chr) 00000461:np 00000463:af(ps) 00000465:mv
        00000468:ng(hausa) 0000046A:ng(yoruba) 0000046D:ru(bak) 0000046E:ch(fr) 00000470:ng(igbo) 00000475:us(haw)
        00000481:nz(mao) 00000485:ru(sah) 00000488:sn 00000492:iq(ku_ara) 00000807:ch 00000809:gb 0000080A:latam 0000080C:be
        00000816:pt 0000081A:rs(latin) 0000083B:se(smi) 00000843:uz 00000C1A:rs 00000C51:bt 00001009:ca 0000100C:ch(fr)
        0000105F:ma(tifinagh) 00001409:nz 00001809:ie 00004009:in(eng) 00010405:cz(qwerty) 00010409:us(dvorak)
        0001040E:hu(qwerty) 00010415:pl(qwertz) 00010416:br 00010418:ro(std) 0001041B:sk(qwerty) 0001041E:th(pat)
        0001041F:tr(f) 00010426:lv 00010427:lt 0001042B:am(western) 0001042F:mk 00010437:ge 00010439:in(bolnagri)
        00010444:ru(tt) 00010451:cn(tib) 0001045A:sy(syc_phonetic) 0001045C:us(chr) 00010480:cn(ug) 0001083B:fi(smi)
        00011009:ca(multix) 00011809:gb(gla) 00020401:ara(azerty) 00020402:bg(phonetic) 00020409:us(intl) 0002040D:il
        00020419:ru(phonetic) 00020422:ua 00020426:lv 00020427:lt(std) 0002042B:am(phonetic) 0002042E:de(dsb)
        00020445:in(ben_inscript) 00020449:in(tamilnet) 00030402:bg 00030409:us(dvorak-l) 00040409:us(dvorak-r)
        00050429:ir 00060408:gr(polytonic) 00090C00:gn 00130C00:mm
        """
}
