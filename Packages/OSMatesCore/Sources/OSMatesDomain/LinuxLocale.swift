import Foundation

// What a new Linux machine's cloud-init sets: its locale, time zone and keyboard layouts, resolved once when its
// creation begins from the request and the person's Mac, and kept by the machine (ADR-0165).
public struct LinuxLocale: Codable, Hashable, Sendable {
    public enum LocaleSource: String, Codable, Hashable, Sendable, CaseIterable {
        case chosen
        // The Mac's language with the Mac's region, or the region its language tag names.
        case mac
        // The Mac's language with its likely region, as glibc has no locale of it in the Mac's region.
        case macLanguage
    }

    public enum KeyboardSource: String, Codable, Hashable, Sendable, CaseIterable {
        case chosen, mac
        // An agent's key names are US positions (ADR-0077).
        case agent
    }

    // LANG, such as de_DE.UTF-8; nil leaves the image's, when glibc has no locale for the Mac's language.
    public var locale: String?
    public var localeSource: LocaleSource
    // An IANA zone.
    public var timeZone: String
    // xkeyboard-config layouts, such as fr or us(dvorak), the first the one a new session starts with.
    public var keyboards: [String]
    public var keyboardSource: KeyboardSource

    public init(
        locale: String?, localeSource: LocaleSource = .chosen, timeZone: String, keyboards: [String],
        keyboardSource: KeyboardSource = .chosen
    ) {
        self.locale = locale
        self.localeSource = localeSource
        self.timeZone = timeZone
        self.keyboards = keyboards
        self.keyboardSource = keyboardSource
    }

    // As `vm info` and the guest's agent show them: `us,fr` or `us(dvorak)`.
    public var keyboardLayouts: String {
        keyboards.joined(separator: ",")
    }

    // Given values are checked; the Mac's fill what is left out and never fail. A language without a locale of glibc's,
    // or of the image's where it holds only `languages`, leaves the image's; an agent's machine gets the US layout
    // alone, as its key names are US positions.
    public static func resolve(
        _ choices: LocaleChoices?, host: HostLocale, forAgent: Bool, languages: [String]? = nil
    ) throws(LinuxLocaleProblems) -> LinuxLocale {
        let choices = choices ?? LocaleChoices()
        var problems: [MachineRequestProblem] = []

        var region = host.region
        if let given = choices.region {
            if let found = MacOSLocale.region(given) {
                region = found
            } else {
                problems.append(MachineRequestProblem(.region, .unknownLinuxRegion(given)))
            }
        }
        // A given region alone counts; else the region the tag names, then the language's likely one.
        let regions: [String?] = choices.region != nil ? [region] : [region, nil]
        var locale: (name: String, source: LocaleSource)?
        if let given = choices.languages {
            let tags = given.filter { !$0.isEmpty }
            if tags.count != 1 {
                problems.append(
                    MachineRequestProblem(.language, tags.isEmpty ? .unknownLanguage("") : .oneLinuxLanguage))
            } else if let found = LinuxLocales.locale(
                language: tags[0], regions: regions, orLikely: choices.region == nil)
            {
                locale = (found, .chosen)
            } else {
                problems.append(
                    MachineRequestProblem(.language, LinuxLocales.refusal(language: tags[0], region: region)))
            }
        } else if let language = host.preferredLanguages.first ?? host.language {
            if choices.region != nil {
                if let found = LinuxLocales.locale(language: language, regions: regions, orLikely: false) {
                    locale = (found, .chosen)
                } else if problems.isEmpty {
                    problems.append(
                        MachineRequestProblem(.region, LinuxLocales.refusal(language: language, region: region)))
                }
            } else if let found = LinuxLocales.locale(language: language, regions: regions, orLikely: false) {
                locale = (found, .mac)
            } else if let found = LinuxLocales.locale(language: language, regions: [], orLikely: true) {
                locale = (found, .macLanguage)
            }
        }
        if let found = locale, let languages {
            let code = String(found.name.prefix { $0 != "_" })
            if !languages.contains(code) {
                if found.source == .chosen {
                    problems.append(
                        MachineRequestProblem(
                            choices.languages != nil ? .language : .region,
                            .linuxLanguageNotInImage(code, languages: languages)))
                }
                locale = nil
            }
        }

        var timeZone = host.timeZone
        if let given = choices.timeZone {
            if let found = MacOSLocale.timeZone(given) {
                timeZone = found
            } else {
                problems.append(MachineRequestProblem(.timeZone, .unknownLinuxTimeZone(given)))
            }
        }

        var keyboards: (layouts: [String], source: KeyboardSource)
        if let given = choices.keyboards {
            do {
                keyboards = (try LinuxKeyboards.parse(given), .chosen)
            } catch {
                problems.append(MachineRequestProblem(.keyboard, error))
                keyboards = ([], .chosen)
            }
        } else if forAgent {
            keyboards = ([LinuxKeyboards.us], .agent)
        } else {
            keyboards = (
                LinuxKeyboards.keyboards(for: HostKeyboardLayout.forNewMachines(host.keyboards, current: nil)), .mac
            )
        }

        guard problems.isEmpty else { throw LinuxLocaleProblems(problems: problems) }
        return LinuxLocale(
            locale: locale?.name, localeSource: locale?.source ?? .mac, timeZone: timeZone,
            keyboards: keyboards.layouts, keyboardSource: keyboards.source)
    }

    // What `vm create` and `vm info` say of it: what cloud-init was given, which a guest without cloud-init never
    // takes.
    public var summary: String {
        guard let locale else {
            return "Its cloud-init was given time zone \(timeZone), keyboard \(keyboardLayouts); the locale stays the "
                + "image's."
        }
        return "Its cloud-init was given locale \(locale), time zone \(timeZone), keyboard \(keyboardLayouts)."
    }
}

public struct LinuxLocaleProblems: Error, Hashable, Sendable {
    public var problems: [MachineRequestProblem]

    public init(problems: [MachineRequestProblem]) {
        self.problems = problems
    }
}

// glibc's UTF-8 locales and how a language tag and a region find one of them (ADR-0165).
public enum LinuxLocales {
    // The language and territory of each UTF-8 locale in glibc 2.42's localedata/SUPPORTED, without modifiers.
    public static let supported: Set<String> = Set(table.split(whereSeparator: \.isWhitespace).map(String.init))

    // The UTF-8 locale for the tag's language in the first region that has one, nil standing for the region the tag
    // names, and then, `orLikely`, the language's likely region. The region must write the language in the tag's
    // script, or its likely one: zh-Hant takes zh_TW, never zh_SG.
    public static func locale(language tag: String, regions: [String?], orLikely: Bool) -> String? {
        let components = Locale.Language.Components(identifier: tag)
        guard let code = components.languageCode?.identifier.lowercased() else { return nil }
        let script = components.script ?? scriptSubtag(of: Locale.Language(identifier: tag).maximalIdentifier)
        var candidates = regions.compactMap { $0 ?? components.region?.identifier }
        if orLikely, let likely = likelyRegion(code, script: script) {
            candidates.append(likely)
        }
        for region in candidates where supported.contains("\(code)_\(region)") {
            if let script, let written = Self.script(of: code, in: region), written != script { continue }
            return "\(code)_\(region).UTF-8"
        }
        return nil
    }

    // The regions glibc has a locale of the tag's language in.
    public static func regions(of tag: String) -> [String] {
        guard let code = Locale.Language.Components(identifier: tag).languageCode?.identifier.lowercased() else {
            return []
        }
        return supported.compactMap { name in
            let parts = name.split(separator: "_")
            return parts.count == 2 && parts[0] == code ? String(parts[1]) : nil
        }.sorted()
    }

    static func refusal(language: String, region: String?) -> MachineRequestProblem.Reason {
        let code = Locale.Language.Components(identifier: language).languageCode?.identifier.lowercased() ?? language
        return .unknownLinuxLocale(region.map { "\(code)_\($0)" } ?? code, regions: regions(of: language))
    }

    private static func likelyRegion(_ code: String, script: Locale.Script?) -> String? {
        let components = Locale.Language.Components(languageCode: Locale.LanguageCode(code), script: script)
        let subtags = Locale.Language(components: components).maximalIdentifier.split(separator: "-").dropFirst()
        return subtags.last.flatMap { $0.count == 2 && $0.allSatisfy(\.isUppercase) ? String($0) : nil }
    }

    private static func script(of code: String, in region: String) -> Locale.Script? {
        let components = Locale.Language.Components(
            languageCode: Locale.LanguageCode(code), region: Locale.Region(region))
        return scriptSubtag(of: Locale.Language(components: components).maximalIdentifier)
    }

    private static func scriptSubtag(of identifier: String) -> Locale.Script? {
        identifier.split(separator: "-").dropFirst().first { $0.count == 4 }.map { Locale.Script(String($0)) }
    }

    private static let table = """
        aa_DJ aa_ER aa_ET af_ZA agr_PE ak_GH am_ET an_ES anp_IN ar_AE ar_BH ar_DZ ar_EG ar_IN ar_IQ ar_JO ar_KW ar_LB
        ar_LY ar_MA ar_OM ar_QA ar_SA ar_SD ar_SS ar_SY ar_TN ar_YE as_IN ast_ES ayc_PE az_AZ az_IR be_BY bem_ZM ber_DZ
        ber_MA bg_BG bhb_IN bho_IN bho_NP bi_VU bn_BD bn_IN bo_CN bo_IN br_FR brx_IN bs_BA byn_ER ca_AD ca_ES ca_FR
        ca_IT ce_RU chr_US ckb_IQ cmn_TW crh_RU crh_UA cs_CZ csb_PL cv_RU cy_GB da_DK de_AT de_BE de_CH de_DE de_IT
        de_LI de_LU doi_IN dsb_DE dv_MV dz_BT el_CY el_GR en_AG en_AU en_BW en_CA en_DK en_GB en_HK en_IE en_IL en_IN
        en_NG en_NZ en_PH en_SC en_SG en_US en_ZA en_ZM en_ZW es_AR es_BO es_CL es_CO es_CR es_CU es_DO es_EC es_ES
        es_GT es_HN es_MX es_NI es_PA es_PE es_PR es_PY es_SV es_US es_UY es_VE et_EE eu_ES fa_IR ff_SN fi_FI fil_PH
        fo_FO fr_BE fr_CA fr_CH fr_FR fr_LU fur_IT fy_DE fy_NL ga_IE gbm_IN gd_GB gez_ER gez_ET gl_ES gu_IN gv_GB ha_NG
        hak_TW he_IL hi_IN hif_FJ hne_IN hr_HR hsb_DE ht_HT hu_HU hy_AM ia_FR id_ID ig_NG ik_CA is_IS it_CH it_IT iu_CA
        ja_JP ka_GE kab_DZ kk_KZ kl_GL km_KH kn_IN ko_KR kok_IN ks_IN ku_TR kv_RU kw_GB ky_KG lb_LU lg_UG li_BE li_NL
        lij_IT ln_CD lo_LA lt_LT ltg_LV lv_LV lzh_TW mag_IN mai_IN mai_NP mdf_RU mfe_MU mg_MG mhr_RU mi_NZ miq_NI
        mjw_IN mk_MK ml_IN mn_MN mni_IN mnw_MM mr_IN ms_MY mt_MT my_MM nan_TW nb_NO nds_DE nds_NL ne_NP nhn_MX niu_NU
        niu_NZ nl_AW nl_BE nl_NL nn_NO nr_ZA nso_ZA oc_FR om_ET om_KE or_IN os_RU pa_IN pa_PK pap_AW pap_CW pl_PL ps_AF
        pt_BR pt_PT quz_PE raj_IN rif_MA ro_RO ru_RU ru_UA rw_RW sa_IN sah_RU sat_IN sc_IT scn_IT sd_IN se_NO sgs_LT
        shn_MM shs_CA si_LK sid_ET sk_SK sl_SI sm_WS so_DJ so_ET so_KE so_SO sq_AL sq_MK sr_ME sr_RS ss_ZA ssy_ER st_ZA
        su_ID sv_FI sv_SE sw_KE sw_TZ szl_PL ta_IN ta_LK tcy_IN te_IN tg_TJ th_TH the_NP ti_ER ti_ET tig_ER tk_TM tl_PH
        tn_ZA to_TO tpi_PG tr_CY tr_TR ts_ZA tt_RU ug_CN uk_UA unm_US ur_IN ur_PK uz_UZ ve_ZA vi_VN wa_BE wae_CH wal_ET
        wo_SN xh_ZA yi_US yo_NG yue_HK yuw_PG zgh_MA zh_CN zh_HK zh_SG zh_TW zu_ZA
        """
}
