//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import GroveAccount
import TroveAPIClient


enum ProfileMapping {
    static func accountDetails(from profile: Trove.Profile, in timeZone: TimeZone) -> AccountDetails {
        var details = AccountDetails()
        var name = PersonNameComponents()
        name.givenName = profile.firstName
        name.familyName = profile.lastName
        details.name = name
        details.genderIdentity = GroveAccount.GenderIdentity(rawValue: profile.gender.rawValue)
        // GroveAccount shows and edits the date of birth as a day in the device's time zone.
        if let dateOfBirth = CalendarDate(profile.dateOfBirth)?.noon(in: timeZone) { details.dateOfBirth = dateOfBirth }
        details.region = profile.region
        details.language = profile.language
        details.phoneNumber = profile.phoneNumber
        return details
    }

    static func profileInput(from details: AccountDetails, in timeZone: TimeZone) -> Trove.ProfileInput {
        Trove.ProfileInput(
            firstName: details.name?.givenName ?? "",
            lastName: details.name?.familyName ?? "",
            gender: details.genderIdentity.flatMap { Trove.GenderIdentity(rawValue: $0.rawValue) } ?? .preferNotToState,
            dateOfBirth: details.dateOfBirth.map { CalendarDate($0, in: timeZone).description } ?? "",
            region: details.region ?? "",
            language: details.language ?? "",
            phoneNumber: details.phoneNumber ?? ""
        )
    }
}
