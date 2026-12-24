//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import GroveAccount
import SwiftUI


extension AccountKeyCategory {
    /// Groups the account keys a participant edits about themselves.
    public static let profile = Self(title: "Profile")
}


// swiftlint:disable attributes - @AccountKey argument lists do not fit on the declaration line
extension AccountDetails {
    // Region and language use the default options. The macro compares explicit options in an order that changes between
    // builds and then randomly refuses the entry view.

    /// The ISO 3166-1 alpha-2 code of the participant's region, which participation criteria can require.
    @AccountKey(
        id: "region",
        name: "Region",
        category: .profile,
        as: String.self,
        displayView: RegionDisplayView.self,
        entryView: RegionEntryView.self
    )
    public var region: String?

    /// The BCP 47 tag of the participant's preferred language, which participation criteria and consent documents use.
    @AccountKey(
        id: "language",
        name: "Language",
        category: .profile,
        as: String.self,
        displayView: LanguageDisplayView.self,
        entryView: LanguageEntryView.self
    )
    public var language: String?

    /// The participant's phone number.
    @AccountKey(id: "phoneNumber", name: "Phone Number", category: .contactDetails, options: .default, as: String.self)
    public var phoneNumber: String?

    /// Read-only marker key whose ``KeycloakConsoleDisplay`` opens the user's Keycloak self-service console.
    @AccountKey(
        id: "keycloakAccountConsole",
        name: "Manage Sign-In & Security",
        category: .credentials,
        options: .display,
        as: String.self,
        displayView: KeycloakConsoleDisplay.self
    )
    public var keycloakAccountConsole: String?
}
// swiftlint:enable attributes


@KeyEntry(\.region, \.language, \.phoneNumber, \.keycloakAccountConsole)
extension AccountKeys {}


extension AccountDetails {
    /// App-level policy: profile is "complete" once all server-required fields are populated.
    var hasRequiredProfileFields: Bool {
        name != nil
            && genderIdentity != nil
            && dateOfBirth != nil
            && region != nil
            && language != nil
            && phoneNumber != nil
    }
}
