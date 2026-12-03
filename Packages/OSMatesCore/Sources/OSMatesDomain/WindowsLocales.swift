import Foundation

// Windows' locale tags with a region, which UserLocale takes, and their LCIDs: 0x1000 for those Windows added from
// Windows 10 without one of their own. From [MS-LCID] section 2.2, updated 2024-04-23.
public enum WindowsLocales {
    public static let tags: [(tag: String, lcid: UInt16)] = table.split(whereSeparator: \.isWhitespace).map { pair in
        let parts = pair.split(separator: ":")
        return (String(parts[0]), UInt16(parts[1], radix: 16) ?? 0x1000)
    }

    public static let unassigned: UInt16 = 0x1000

    // The listed tag, in [MS-LCID]'s case, of a tag in any case.
    public static func listed(_ tag: String) -> String? {
        let key = tag.replacingOccurrences(of: "_", with: "-").lowercased()
        return index[key].map { tags[$0].tag }
    }

    public static func lcid(of tag: String) -> UInt16? {
        index[tag.replacingOccurrences(of: "_", with: "-").lowercased()].map { tags[$0].lcid }
    }

    // A display language's LANGID, which every keyboard sits under; US English's when it has none of its own.
    public static func languageID(of tag: String) -> String {
        let lcid = lcid(of: tag).flatMap { $0 == unassigned ? nil : $0 } ?? 0x0409
        return String(format: "%04X", lcid)
    }

    // The tag of an input language's LANGID: the first that [MS-LCID] lists with it.
    public static func tag(ofLanguageID languageID: some StringProtocol) -> String? {
        guard languageID.count == 4, let lcid = UInt16(languageID, radix: 16), lcid != unassigned else { return nil }
        return tags.first { $0.lcid == lcid }?.tag
    }

    private static let index: [String: Int] = Dictionary(
        tags.enumerated().map { ($0.element.tag.lowercased(), $0.offset) }, uniquingKeysWith: { first, _ in first })

    // The region format for the Mac's locale: its own tag when Windows lists it, else its region's main language there,
    // else the display language's likely region.
    public static func regionFormat(
        language: String?, script: String?, region: String?, displayLanguage: String
    ) -> (tag: String, source: WindowsSetup.RegionSource) {
        if let language, let region {
            for candidate in candidates(language: language, script: script, region: region) {
                if let tag = listed(candidate) { return (tag, .macLocale) }
            }
        }
        if let region, let likely = likely("und-\(region)") {
            for candidate in candidates(language: likely.language, script: likely.script, region: region) {
                if let tag = listed(candidate) { return (tag, .macRegion) }
            }
        }
        if let tag = listed(displayLanguage) { return (tag, .displayLanguage) }
        if let likely = likely(displayLanguage), let region = likely.region {
            for candidate in candidates(language: likely.language, script: likely.script, region: region) {
                if let tag = listed(candidate) { return (tag, .displayLanguage) }
            }
        }
        return ("en-US", .displayLanguage)
    }

    private static func candidates(language: String, script: String?, region: String) -> [String] {
        (script.map { ["\(language)-\($0)-\(region)"] } ?? []) + ["\(language)-\(region)"]
    }

    // Unicode's likely subtags, as the Mac's ICU gives them.
    private static func likely(_ identifier: String) -> (language: String, script: String?, region: String?)? {
        let maximal = Locale.Language(identifier: Locale.Language(identifier: identifier).maximalIdentifier)
        guard let language = maximal.languageCode?.identifier, language != "und" else { return nil }
        return (language, maximal.script?.identifier, maximal.region?.identifier)
    }

    private static let table = """
        aa-DJ:1000 aa-ER:1000 aa-ET:1000 af-NA:1000 af-ZA:0436 agq-CM:1000 ak-GH:1000 sq-AL:041C sq-MK:1000 gsw-FR:0484
        gsw-LI:1000 gsw-CH:1000 am-ET:045E ar-DZ:1401 ar-BH:3C01 ar-TD:1000 ar-KM:1000 ar-DJ:1000 ar-EG:0C01 ar-ER:1000
        ar-IQ:0801 ar-IL:1000 ar-JO:2C01 ar-KW:3401 ar-LB:3001 ar-LY:1001 ar-MR:1000 ar-MA:1801 ar-OM:2001 ar-PS:1000
        ar-QA:4001 ar-SA:0401 ar-SO:1000 ar-SS:1000 ar-SD:1000 ar-SY:2801 ar-TN:1C01 ar-AE:3801 ar-001:1000 ar-YE:2401
        hy-AM:042B as-IN:044D ast-ES:1000 asa-TZ:1000 az-Cyrl-AZ:082C az-Latn-AZ:042C ksf-CM:1000 bm-Latn-ML:1000
        bn-BD:0845 bn-IN:0445 bas-CM:1000 ba-RU:046D eu-ES:042D be-BY:0423 bem-ZM:1000 bez-TZ:1000 bho-Deva-IN:1000
        byn-ER:1000 brx-IN:1000 bs-Cyrl-BA:201A bs-Latn-BA:141A br-FR:047E bg-BG:0402 my-MM:0455 ca-AD:1000 ca-FR:1000
        ca-IT:1000 ca-ES:0403 ceb-Latn-PH:1000 tzm-Arab-MA:045F tzm-Latn-MA:1000 ku-Arab-IQ:0492 ccp-Cakm-BD:1000
        ccp-Cakm-IN:1000 ce-RU:1000 chr-Cher-US:045C cgg-UG:1000 zh-CN:0804 zh-SG:1004 zh-HK:0C04 zh-MO:1404 zh-TW:0404
        cu-RU:1000 cv-Cyrl-RU:1000 swc-CD:1000 kw-GB:1000 co-FR:0483 hr-HR:041A hr-BA:101A cs-CZ:0405 da-DK:0406
        da-GL:1000 prs-AF:048C dv-MV:0465 dua-CM:1000 nl-AW:1000 nl-BE:0813 nl-BQ:1000 nl-CW:1000 nl-NL:0413 nl-SX:1000
        nl-SR:1000 dz-BT:0C51 ebu-KE:1000 en-AS:1000 en-AI:1000 en-AG:1000 en-AU:0C09 en-AT:1000 en-BS:1000 en-BB:1000
        en-BE:1000 en-BZ:2809 en-BM:1000 en-BW:1000 en-IO:1000 en-VG:1000 en-BI:1000 en-CM:1000 en-CA:1009 en-029:2409
        en-KY:1000 en-CX:1000 en-CC:1000 en-CK:1000 en-CY:1000 en-DK:1000 en-DM:1000 en-ER:1000 en-150:1000 en-FK:1000
        en-FI:1000 en-FJ:1000 en-GM:1000 en-DE:1000 en-GH:1000 en-GI:1000 en-GD:1000 en-GU:1000 en-GG:1000 en-GY:1000
        en-HK:3C09 en-IN:4009 en-IE:1809 en-IM:1000 en-IL:1000 en-JM:2009 en-JE:1000 en-KE:1000 en-KI:1000 en-LS:1000
        en-LR:1000 en-MO:1000 en-MG:1000 en-MW:1000 en-MY:4409 en-MV:1000 en-MT:1000 en-MH:1000 en-MU:1000 en-FM:1000
        en-MS:1000 en-NA:1000 en-NR:1000 en-NL:1000 en-NZ:1409 en-NG:1000 en-NU:1000 en-NF:1000 en-MP:1000 en-PK:1000
        en-PW:1000 en-PG:1000 en-PN:1000 en-PR:1000 en-PH:3409 en-RW:1000 en-KN:1000 en-LC:1000 en-VC:1000 en-WS:1000
        en-SC:1000 en-SL:1000 en-SG:4809 en-SX:1000 en-SI:1000 en-SB:1000 en-ZA:1C09 en-SS:1000 en-SH:1000 en-SD:1000
        en-SZ:1000 en-SE:1000 en-CH:1000 en-TZ:1000 en-TK:1000 en-TO:1000 en-TT:2C09 en-TC:1000 en-TV:1000 en-UG:1000
        en-AE:4C09 en-GB:0809 en-US:0409 en-UM:1000 en-VI:1000 en-VU:1000 en-001:1000 en-ZM:1000 en-ZW:3009 eo-001:1000
        et-EE:0425 ee-GH:1000 ee-TG:1000 ewo-CM:1000 fo-DK:1000 fo-FO:0438 fil-PH:0464 fi-FI:040B fr-DZ:1000 fr-BE:080C
        fr-BJ:1000 fr-BF:1000 fr-BI:1000 fr-CM:2C0C fr-CA:0C0C fr-029:1C0C fr-CF:1000 fr-TD:1000 fr-KM:1000 fr-CG:1000
        fr-CD:240C fr-CI:300C fr-DJ:1000 fr-GQ:1000 fr-FR:040C fr-GF:1000 fr-PF:1000 fr-GA:1000 fr-GP:1000 fr-GN:1000
        fr-HT:3C0C fr-LU:140C fr-MG:1000 fr-ML:340C fr-MQ:1000 fr-MR:1000 fr-MU:1000 fr-YT:1000 fr-MA:380C fr-NC:1000
        fr-NE:1000 fr-MC:180C fr-RE:200C fr-RW:1000 fr-BL:1000 fr-MF:1000 fr-PM:1000 fr-SN:280C fr-SC:1000 fr-CH:100C
        fr-SY:1000 fr-TG:1000 fr-TN:1000 fr-VU:1000 fr-WF:1000 fy-NL:0462 fur-IT:1000 ff-Latn-BF:1000 ff-CM:1000
        ff-Latn-CM:1000 ff-Latn-GM:1000 ff-Latn-GH:1000 ff-GN:1000 ff-Latn-GN:1000 ff-Latn-GW:1000 ff-Latn-LR:1000
        ff-MR:1000 ff-Latn-MR:1000 ff-Latn-NE:1000 ff-NG:0467 ff-Latn-NG:0467 ff-Latn-SN:0867 ff-Latn-SL:1000 gl-ES:0456
        lg-UG:1000 ka-GE:0437 de-AT:0C07 de-BE:1000 de-DE:0407 de-IT:1000 de-LI:1407 de-LU:1007 de-CH:0807 el-CY:1000
        el-GR:0408 kl-GL:046F gn-PY:0474 gu-IN:0447 guz-KE:1000 bgc-Deva-IN:1000 ha-Latn-GH:1000 ha-Latn-NE:1000
        ha-Latn-NG:0468 haw-US:0475 he-IL:040D hi-IN:0439 hi-Latn-IN:1000 hu-HU:040E is-IS:040F ig-NG:0470 id-ID:0421
        ia-FR:1000 ia-001:1000 iu-Latn-CA:085D iu-Cans-CA:045D ga-IE:083C it-IT:0410 it-SM:1000 it-CH:0810 it-VA:1000
        ja-JP:0411 jv-Latn-ID:1000 dyo-SN:1000 kea-CV:1000 kab-DZ:1000 kgp-Latn-BR:1000 kkj-CM:1000 kln-KE:1000
        kam-KE:1000 kn-IN:044B kr-Latn-NG:0471 ks-Arab-IN:1000 ks-Deva-IN:0860 kk-KZ:043F km-KH:0453 quc-Latn-GT:0486
        ki-KE:1000 rw-RW:0487 sw-KE:0441 sw-TZ:1000 sw-UG:1000 kok-IN:0457 ko-KR:0412 ko-KP:1000 khq-ML:1000 ses-ML:1000
        nmg-CM:1000 ky-KG:0440 ku-Arab-IR:1000 lkt-US:1000 lag-TZ:1000 lo-LA:0454 la-VA:0476 lv-LV:0426 ln-AO:1000
        ln-CF:1000 ln-CG:1000 ln-CD:1000 lt-LT:0427 nds-DE:1000 nds-NL:1000 dsb-DE:082E lu-CD:1000 luo-KE:1000
        lb-LU:046E luy-KE:1000 mk-MK:042F jmc-TZ:1000 mgh-MZ:1000 kde-TZ:1000 mg-MG:1000 ms-BN:083E ms-MY:043E
        ml-IN:044C mt-MT:043A gv-IM:1000 mi-NZ:0481 arn-CL:047A mr-IN:044E mas-KE:1000 mas-TZ:1000 mzn-IR:1000
        mer-KE:1000 mgo-CM:1000 moh-CA:047C mn-MN:0450 mn-Mong-CN:0850 mn-Mong-MN:0C50 mfe-MU:1000 mua-CM:1000
        nqo-GN:1000 naq-NA:1000 ne-IN:0861 ne-NP:0461 nnh-CM:1000 jgo-CM:1000 yrl-Latn-BR:1000 yrl-Latn-CO:1000
        yrl-Latn-VE:1000 lrc-IQ:1000 lrc-IR:1000 nd-ZW:1000 nb-NO:0414 nn-NO:0814 nb-SJ:1000 nus-SD:1000 nus-SS:1000
        nyn-UG:1000 oc-FR:0482 oc-ES:1000 or-IN:0448 om-ET:0472 om-KE:1000 os-GE:1000 os-RU:1000 ps-AF:0463 ps-PK:1000
        fa-AF:1000 fa-IR:0429 pl-PL:0415 pt-AO:1000 pt-BR:0416 pt-CV:1000 pt-GQ:1000 pt-GW:1000 pt-LU:1000 pt-MO:1000
        pt-MZ:1000 pt-PT:0816 pt-ST:1000 pt-CH:1000 pt-TL:1000 prg-001:1000 pa-IN:0446 pa-Arab-PK:0846 quz-BO:046B
        quz-EC:086B quz-PE:0C6B raj-Deva-IN:1000 ksh-DE:1000 ro-MD:0818 ro-RO:0418 rm-CH:0417 rof-TZ:1000 rn-BI:1000
        ru-BY:1000 ru-KZ:1000 ru-KG:1000 ru-MD:0819 ru-RU:0419 ru-UA:1000 rwk-TZ:1000 ssy-ER:1000 sah-RU:0485
        saq-KE:1000 smn-FI:243B smj-NO:103B smj-SE:143B se-FI:0C3B se-NO:043B se-SE:083B sms-FI:203B sma-NO:183B
        sma-SE:1C3B sg-CF:1000 sbp-TZ:1000 sa-IN:044F sc-Latn-IT:1000 gd-GB:0491 seh-MZ:1000 sr-Cyrl-BA:1C1A
        sr-Cyrl-ME:301A sr-Cyrl-RS:281A sr-Cyrl-CS:0C1A sr-Latn-BA:181A sr-Latn-ME:2C1A sr-Latn-RS:241A sr-Latn-CS:081A
        nso-ZA:046C tn-BW:0832 tn-ZA:0432 ksb-TZ:1000 sn-Latn-ZW:1000 sd-Arab-PK:0859 si-LK:045B sk-SK:041B sl-SI:0424
        xog-UG:1000 so-DJ:1000 so-ET:1000 so-KE:1000 so-SO:0477 st-ZA:0430 nr-ZA:1000 st-LS:1000 es-AR:2C0A es-BZ:1000
        es-VE:200A es-BO:400A es-BR:1000 es-CL:340A es-CO:240A es-CR:140A es-CU:5C0A es-DO:1C0A es-EC:300A es-SV:440A
        es-GQ:1000 es-GT:100A es-HN:480A es-419:580A es-MX:080A es-NI:4C0A es-PA:180A es-PY:3C0A es-PE:280A es-PH:1000
        es-PR:500A es-ES:0C0A es-US:540A es-UY:380A zgh-Tfng-MA:1000 ss-ZA:1000 ss-SZ:1000 sv-AX:1000 sv-FI:081D
        sv-SE:041D syr-SY:045A shi-Tfng-MA:1000 shi-Latn-MA:1000 dav-KE:1000 tg-Cyrl-TJ:0428 tzm-Latn-DZ:085F ta-IN:0449
        ta-MY:1000 ta-SG:1000 ta-LK:0849 twq-NE:1000 tt-RU:0444 te-IN:044A teo-KE:1000 teo-UG:1000 th-TH:041E bo-IN:1000
        bo-CN:0451 tig-ER:1000 ti-ER:0873 ti-ET:0473 to-TO:1000 ts-ZA:0431 tr-CY:1000 tr-TR:041F tk-TM:0442 uk-UA:0422
        hsb-DE:042E ur-IN:0820 ur-PK:0420 ug-CN:0480 uz-Arab-AF:1000 uz-Cyrl-UZ:0843 uz-Latn-UZ:0443 vai-Vaii-LR:1000
        vai-Latn-LR:1000 ca-ES-valencia:0803 ve-ZA:0433 vi-VN:042A vo-001:1000 vun-TZ:1000 wae-CH:1000 cy-GB:0452
        wal-ET:1000 wo-SN:0488 xh-ZA:0434 yav-CM:1000 ii-CN:0478 yi-001:043D yo-BJ:1000 yo-NG:046A dje-NE:1000
        zu-ZA:0435
        """
}
