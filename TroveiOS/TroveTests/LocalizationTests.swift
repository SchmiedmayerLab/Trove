//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import Testing


struct LocalizationTests {
    /// Texts of the consent, profile and task screens that a German participant reads.
    @Test(arguments: [
        "This version of the app cannot run revision %lld. Your enrollment stays at revision %lld.",
        "You do not meet the requirements of revision %lld. Your enrollment stays at revision %lld.",
        "Submitting this consent will update your enrollment to revision %lld.",
        "Region",
        "Language",
        "Study",
        "Due %@",
        "The study did not accept your consent. Review it and submit it again.",
        "Your consent is too large to submit. Please contact the study team.",
        "Your consent is saved and still being sent. This can take a few minutes. The app sends it for you, and you can close this view."
    ])
    func germanTranslationIsIncluded(key: String) throws {
        let path = try #require(Bundle.main.path(forResource: "de", ofType: "lproj"))
        let german = try #require(Bundle(path: path))
        let missing = "missing"
        #expect(german.localizedString(forKey: key, value: missing, table: nil) != missing)
    }

    @Test(arguments: ["Your consent is still being sent", "You can start this task once the study has received your consent."])
    func germanTranslationOfTheTaskFormIsIncluded(key: String) throws {
        let form = try #require(Bundle.main.url(forResource: "TroveParticipant_TroveParticipantUI", withExtension: "bundle"))
        let path = try #require(Bundle(url: form)?.path(forResource: "de", ofType: "lproj"))
        let german = try #require(Bundle(path: path))
        let missing = "missing"
        #expect(german.localizedString(forKey: key, value: missing, table: nil) != missing)
    }
}
