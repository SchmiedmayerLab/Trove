//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import GroveLocalization


extension LocalizationKey {
    /// Whether the key names the language and script of `language`, in any region. A missing script is the likely one.
    func hasLanguageAndScript(of language: Locale.Language) -> Bool {
        let languages = [Locale.Language(identifier: description), language].map { Locale.Language(identifier: $0.maximalIdentifier) }
        return languages[0].languageCode == languages[1].languageCode && languages[0].script == languages[1].script
    }
}
