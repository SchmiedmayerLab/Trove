//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import Testing
import TroveAPITypes


struct LocaleCodesTests {
    @Test(arguments: ["US", "DE", "GB", "JP", "BR", "PR"])
    func containsCountriesAndTerritories(code: String) {
        #expect(LocaleCodes.regions.contains(code))
    }

    @Test(arguments: ["", "us", "USA", "Germany", "EU", "QO", "ZZ", "001", "419"])
    func excludesOtherRegions(code: String) {
        #expect(!LocaleCodes.regions.contains(code))
    }

    @Test(arguments: ["en", "de", "es", "zh", "ar", "vi", "ko", "ht", "yue", "haw"])
    func containsLanguages(code: String) {
        #expect(LocaleCodes.languages.contains(code))
        #expect(LocaleCodes.isLanguageTag(code))
    }

    @Test(arguments: ["en-US", "de-DE", "pt-BR", "zh-Hant-TW", "es-419"])
    func acceptsLanguageTags(tag: String) {
        #expect(LocaleCodes.isLanguageTag(tag))
    }

    @Test(arguments: ["", "German", "EN", "en_US", "en-us", "en-ZZ", "xx", "und", "mul", "zxx", "de-", "en-Abcd"])
    func rejectsOtherLanguages(tag: String) {
        #expect(!LocaleCodes.isLanguageTag(tag))
    }

    @Test
    func regionalVariantsShareTheSpokenLanguage() {
        let english = Locale.Language(identifier: "en")
        #expect(Locale.Language(identifier: "en-US") != english)
        #expect(LocaleCodes.spokenLanguage(of: "en-US") == english)
        #expect(LocaleCodes.spokenLanguage(of: "en") == english)
        #expect(LocaleCodes.spokenLanguage(of: "de-DE") != english)
    }
}
