//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import GroveAccount
import TroveAPITypes


/// The standard codes a participant can choose for a profile field.
enum ProfileCodes {
    case region, language

    struct Option: Identifiable {
        let code: String
        let name: String

        var id: String { code }
    }

    var title: LocalizedStringResource {
        switch self {
        case .region: AccountKeys.region.name
        case .language: AccountKeys.language.name
        }
    }

    /// Country and territory codes, or the language tags of the regional variants the system knows. A consent document is
    /// published for a language and region, so a language without a region is not offered.
    private var codes: Set<String> {
        switch self {
        case .region:
            LocaleCodes.regions
        case .language:
            Set(Locale.availableIdentifiers.map { Locale.identifier(.bcp47, from: $0) }.filter { tag in
                LocaleCodes.isLanguageTag(tag) && tag.split(separator: "-").dropFirst().contains { $0.utf8.count < 4 }
            })
        }
    }

    func name(of code: String, in locale: Locale) -> String? {
        switch self {
        case .region: locale.localizedString(forRegionCode: code)
        case .language: locale.localizedString(forIdentifier: code)
        }
    }

    /// The codes with their names in the language of `locale`, sorted by name.
    func options(in locale: Locale) -> [Option] {
        codes
            .compactMap { code in name(of: code, in: locale).map { Option(code: code, name: $0) } }
            .sorted { $0.name.compare($1.name, locale: locale) == .orderedAscending }
    }
}
