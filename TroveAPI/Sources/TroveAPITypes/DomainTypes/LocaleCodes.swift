//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation


/// The standard region and language codes shared by participant profiles and participation criteria.
public enum LocaleCodes {
    /// ISO 3166-1 alpha-2 codes of countries and territories, such as `US`, with the reserved and user-assigned codes that
    /// the system lists as territories, such as `AC` and `XK`.
    public static let regions = Set(
        Locale.Region.isoRegions.filter { $0.identifier.utf8.count == 2 && $0.subRegions.isEmpty }.map(\.identifier)
    )

    /// ISO 639 codes, such as `en`, without the special codes that name no language.
    public static let languages = Set(
        Locale.LanguageCode.isoLanguageCodes.map(\.identifier).filter { code in
            LanguageTag(rawValue: code) != nil && Locale.Language(identifier: code).languageCode?.identifier == code
        }
    )

    /// Whether `tag` is a language tag that uses only standard codes, such as `en` or `en-US`.
    public static func isLanguageTag(_ tag: String) -> Bool {
        let subtags = tag.split(separator: "-").map(String.init)
        guard LanguageTag(rawValue: tag) != nil, let language = subtags.first, languages.contains(language) else {
            return false
        }
        return subtags.dropFirst().allSatisfy { subtag in
            switch subtag.utf8.count {
            case 4: Locale.Script(subtag).isISOScript
            case 2: regions.contains(subtag)
            default: Locale.Region(subtag).isISORegion
            }
        }
    }

    /// The language a participant with the profile language `tag` speaks. Participation criteria name a language without
    /// its script and region, so `en-US` and `en-GB` both match `en`.
    public static func spokenLanguage(of tag: String) -> Locale.Language {
        Locale.Language(identifier: String(tag.prefix { $0 != "-" }))
    }
}
