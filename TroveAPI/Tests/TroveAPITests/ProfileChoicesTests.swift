//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Testing
import TroveAPITypes


/// A snapshot of the profile codes that the app's lists contain with the locale data of macOS 27.2. The app and the server
/// read their code lists from the system they run on, so this checks on the server's platform that it accepts these
/// choices. Choices that a later system adds are not part of it.
struct ProfileChoicesTests {
    private static let languages = """
        af-NA af-ZA agq-CM ain-JP ak-GH am-ET apw-US ar-001 ar-AE ar-BH ar-DJ ar-DZ ar-EG ar-EH ar-ER ar-IL ar-IQ ar-JO ar-KM ar-KW ar-LB
        ar-LY ar-MA ar-MR ar-OM ar-PS ar-QA ar-SA ar-SD ar-SO ar-SS ar-SY ar-TD ar-TN ar-YE arn-CL as-IN asa-TZ ast-ES az-AZ az-Cyrl-AZ
        ba-RU bas-CM be-BY bem-ZM ber-Latn-MA ber-Tfng-MA bez-TZ bg-BG bgc-IN bho-IN blo-BJ bm-ML bn-BD bn-IN bo-CN bo-IN br-FR brx-IN
        bs-BA bs-Cyrl-BA bua-RU byn-ER ca-AD ca-ES ca-FR ca-IT ccp-BD ccp-IN ce-RU ceb-PH cgg-UG cho-US chr-US cic-US ckb-IQ ckb-IR co-FR
        cs-CZ csw-CA cv-RU cy-GB da-DK da-GL dav-KE de-AT de-BE de-CH de-DE de-IT de-LI de-LU dje-NE doi-IN dsb-DE dua-CM dv-MV dyo-SN
        dz-BT ebu-KE ee-GH ee-TG el-CY el-GR en-001 en-150 en-AE en-AG en-AI en-AL en-AR en-AS en-AT en-AU en-BB en-BD en-BE en-BG en-BI
        en-BM en-BN en-BR en-BS en-BW en-BZ en-CA en-CC en-CH en-CK en-CL en-CM en-CN en-CO en-CV en-CX en-CY en-CZ en-DE en-DG en-DK
        en-DM en-EE en-ER en-ES en-FI en-FJ en-FK en-FM en-FR en-GB en-GD en-GE en-GG en-GH en-GI en-GM en-GR en-GS en-GU en-GY en-HK
        en-HU en-ID en-IE en-IL en-IM en-IN en-IO en-IT en-JE en-JM en-JP en-KE en-KI en-KN en-KR en-KY en-LC en-LR en-LS en-LT en-LV
        en-MG en-MH en-MM en-MO en-MP en-MS en-MT en-MU en-MV en-MW en-MX en-MY en-NA en-NF en-NG en-NL en-NO en-NR en-NU en-NZ en-PG
        en-PH en-PK en-PL en-PN en-PR en-PT en-PW en-RO en-RU en-RW en-SA en-SB en-SC en-SD en-SE en-SG en-SH en-SI en-SK en-SL en-SS
        en-SX en-SZ en-TC en-TH en-TK en-TO en-TR en-TT en-TV en-TW en-TZ en-UA en-UG en-UM en-US en-VC en-VG en-VI en-VU en-WS en-ZA
        en-ZM en-ZW eo-001 es-003 es-419 es-AG es-AR es-BB es-BM es-BO es-BQ es-BR es-BS es-BZ es-CA es-CL es-CO es-CR es-CU es-CW es-DM
        es-DO es-EA es-EC es-ES es-GD es-GQ es-GT es-GY es-HN es-HT es-IC es-KN es-KY es-LC es-MX es-NI es-PA es-PE es-PH es-PR es-PY
        es-SV es-TC es-TT es-US es-UY es-VC es-VE es-VG es-VI et-EE eu-ES ewo-CM fa-AF fa-IR ff-Adlm-BF ff-Adlm-CM ff-Adlm-GH ff-Adlm-GM
        ff-Adlm-GN ff-Adlm-GW ff-Adlm-LR ff-Adlm-MR ff-Adlm-NE ff-Adlm-NG ff-Adlm-SL ff-Adlm-SN ff-BF ff-CM ff-GH ff-GM ff-GN ff-GW ff-LR
        ff-MR ff-NE ff-NG ff-SL ff-SN fi-FI fil-PH fo-DK fo-FO fr-BE fr-BF fr-BI fr-BJ fr-BL fr-CA fr-CD fr-CF fr-CG fr-CH fr-CI fr-CM
        fr-DJ fr-DZ fr-FR fr-GA fr-GF fr-GN fr-GP fr-GQ fr-HT fr-KM fr-LU fr-MA fr-MC fr-MF fr-MG fr-ML fr-MQ fr-MR fr-MU fr-NC fr-NE
        fr-PF fr-PM fr-RE fr-RW fr-SC fr-SN fr-SY fr-TD fr-TG fr-TN fr-VU fr-WF fr-YT fur-IT fy-NL ga-GB ga-IE gaa-GH gd-GB gl-ES gn-PY
        gsw-CH gsw-FR gsw-LI gu-IN guz-KE gv-IM ha-GH ha-NE ha-NG haw-US he-IL hi-IN hi-Latn-IN hmn-CN hr-BA hr-HR hsb-DE ht-HT hu-HU
        hy-AM ia-001 id-ID ie-EE ig-NG ii-CN io-001 is-IS it-CH it-IT it-SM it-VA iu-CA ja-JP jbo-001 jgo-CM jmc-TZ jv-ID ka-GE kab-DZ
        kaj-NG kam-KE kcg-NG kde-TZ kea-CV kgp-BR khq-ML ki-KE kk-Arab-CN kk-KZ kkj-CM kl-GL kln-KE km-KH kn-IN ko-CN ko-KP ko-KR kok-IN
        kok-Latn-IN kpe-GN kpe-LR ks-Arab-IN ks-Deva-IN ks-IN ksb-TZ ksf-CM ksh-DE ku-Latn-IQ ku-Latn-SY ku-Latn-TR ku-TR kw-GB
        kxv-Deva-IN kxv-Latn-IN kxv-Orya-IN kxv-Telu-IN ky-KG lag-TZ lb-LU lg-UG lij-IT lkt-US lmo-IT ln-AO ln-CD ln-CF ln-CG lo-LA lrc-IQ
        lrc-IR lt-LT lu-CD luo-KE luy-KE lv-LV mai-IN mas-KE mas-TZ mer-KE mfe-MU mg-MG mgh-MZ mgo-CM mi-NZ mic-CA mid-IQ mk-MK ml-IN
        mn-MN mni-Beng-IN mni-Mtei-IN moh-CA mr-IN ms-Arab-BN ms-Arab-MY ms-BN ms-ID ms-MY ms-SG mt-MT mua-CM mus-US my-MM myv-RU mzn-IR
        naq-NA nb-NO nb-SJ nd-ZW nds-DE nds-NL ne-IN ne-NP nl-AW nl-BE nl-BQ nl-CW nl-NL nl-SR nl-SX nmg-CM nn-NO nnh-CM nnp-IN nqo-GN
        nr-ZA nso-ZA nus-SS nv-US ny-MW nyn-UG oc-ES oc-FR om-ET om-KE or-IN os-GE os-RU osa-US pa-Arab-PK pa-Aran-PK pa-IN pcm-NG pl-PL
        pms-IT pqm-CA prg-PL ps-AF ps-PK pt-AO pt-BR pt-CH pt-CV pt-FR pt-GQ pt-GW pt-LU pt-MO pt-MZ pt-PT pt-ST pt-TL qu-BO qu-EC qu-PE
        raj-IN rej-ID rej-Rjng-ID rhg-Rohg-BD rhg-Rohg-MM rm-CH rn-BI ro-MD ro-RO rof-TZ ru-BY ru-KG ru-KZ ru-MD ru-RU ru-UA rw-RW rwk-TZ
        sa-IN sah-RU saq-KE sat-Deva-IN sat-Olck-IN sbp-TZ sc-IT scn-IT sd-Arab-PK sd-Deva-IN se-FI se-NO se-SE seh-MZ ses-ML sg-CF shi-MA
        shi-Tfng-MA shn-MM shn-TH si-LK sk-SK sl-SI sm-AS sm-WS smn-FI sn-ZW so-DJ so-ET so-KE so-SO sq-AL sq-MK sq-XK sr-BA sr-Latn-BA
        sr-Latn-ME sr-Latn-RS sr-Latn-XK sr-ME sr-RS sr-XK ss-SZ ss-ZA st-LS st-ZA su-Latn-ID sv-AX sv-FI sv-SE sw-CD sw-KE sw-TZ sw-UG
        syr-IQ syr-SY szl-PL ta-IN ta-LK ta-MY ta-SG te-IN teo-KE teo-UG tg-TJ th-TH ti-ER ti-ET tig-ER tk-TM tn-BW tn-ZA to-TO tok-001
        tr-CY tr-TR trv-TW ts-ZA tt-RU twq-NE tyv-RU tzm-MA ug-CN uk-UA ur-Arab-IN ur-Arab-PK ur-IN ur-PK uz-Arab-AF uz-Cyrl-UZ uz-UZ
        vai-LR vai-Latn-LR ve-ZA vec-IT vi-VN vmw-MZ vun-TZ wa-BE wae-CH wal-ET wo-SN xh-ZA xnr-IN xog-UG yav-CM yi-UA yo-BJ yo-NG yrl-BR
        yrl-CO yrl-VE yue-CN yue-HK yue-Hant-CN yue-MO za-CN zgh-MA zh-CN zh-HK zh-Hans-HK zh-Hans-JP zh-Hans-MO zh-Hans-MY zh-Hant-CN
        zh-Hant-JP zh-Hant-MY zh-MO zh-SG zh-TW zu-ZA
        """.split(whereSeparator: \.isWhitespace).map(String.init)

    private static let regions = """
        AC AD AE AF AG AI AL AM AO AQ AR AS AT AU AW AX AZ BA BB BD BE BF BG BH BI BJ BL BM BN BO BQ BR BS BT BV BW BY BZ CA CC CD CF CG
        CH CI CK CL CM CN CO CP CQ CR CU CV CW CX CY CZ DE DG DJ DK DM DO DZ EA EC EE EG EH ER ES ET FI FJ FK FM FO FR GA GB GD GE GF GG
        GH GI GL GM GN GP GQ GR GS GT GU GW GY HK HM HN HR HT HU IC ID IE IL IM IN IO IQ IR IS IT JE JM JO JP KE KG KH KI KM KN KP KR KW
        KY KZ LA LB LC LI LK LR LS LT LU LV LY MA MC MD ME MF MG MH MK ML MM MN MO MP MQ MR MS MT MU MV MW MX MY MZ NA NC NE NF NG NI NL
        NO NP NR NU NZ OM PA PE PF PG PH PK PL PM PN PR PS PT PW PY QA RE RO RS RU RW SA SB SC SD SE SG SH SI SJ SK SL SM SN SO SR SS ST
        SV SX SY SZ TA TC TD TF TG TH TJ TK TL TM TN TO TR TT TV TW TZ UA UG UM US UY UZ VA VC VE VG VI VN VU WF WS XK YE YT ZA ZM ZW
        """.split(whereSeparator: \.isWhitespace).map(String.init)

    @Test
    func everyOfferedLanguageIsAccepted() {
        #expect(Self.languages.count == 717)
        let refused = Self.languages.filter { !LocaleCodes.isLanguageTag($0) }
        #expect(refused.isEmpty)
    }

    @Test
    func everyOfferedRegionIsAccepted() {
        #expect(Self.regions.count == 257)
        let refused = Self.regions.filter { !LocaleCodes.regions.contains($0) }
        #expect(refused.isEmpty)
    }
}
