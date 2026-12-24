//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import GroveAccount
import Testing
@testable import Trove
import TroveAPIClient


struct ProfileMappingTests {
    private static let zones = ["America/Los_Angeles", "UTC", "Europe/Berlin", "Asia/Tokyo", "Pacific/Auckland", "Pacific/Kiritimati"]

    private static func profile(dateOfBirth: String) -> Trove.Profile {
        Trove.Profile(
            id: "alice",
            firstName: "Alice",
            lastName: "Participant",
            email: "alice@example.test",
            gender: .preferNotToState,
            dateOfBirth: dateOfBirth,
            region: "US",
            language: "en-US",
            phoneNumber: ""
        )
    }

    /// The date picker keeps the time of day at which the participant opened it.
    @Test(arguments: zones, [0, 3, 9, 20, 23])
    func pickedDayIsTheStoredDay(zone: String, hour: Int) throws {
        let timeZone = try #require(TimeZone(identifier: zone))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        var details = AccountDetails()
        // Europe/Berlin changes its clocks on this day.
        details.dateOfBirth = try #require(calendar.date(from: DateComponents(year: 1990, month: 3, day: 25, hour: hour)))
        #expect(ProfileMapping.profileInput(from: details, in: timeZone).dateOfBirth == "1990-03-25")
    }

    @Test(arguments: zones, ["1990-03-25", "2000-02-29", "2008-01-01"])
    func storedDayIsShownAndSavedUnchanged(zone: String, day: String) throws {
        let timeZone = try #require(TimeZone(identifier: zone))
        let details = ProfileMapping.accountDetails(from: Self.profile(dateOfBirth: day), in: timeZone)
        var style = Date.ISO8601FormatStyle(timeZone: timeZone)
        style = style.year().month().day()
        #expect(try #require(details.dateOfBirth).formatted(style) == day)
        #expect(ProfileMapping.profileInput(from: details, in: timeZone).dateOfBirth == day)
    }

    @Test
    func profileChoicesAreNamedStandardCodesWithARegion() {
        let locale = Locale(identifier: "en_US")
        let regions = ProfileCodes.region.options(in: locale)
        let languages = ProfileCodes.language.options(in: locale)
        #expect(regions.contains { $0.code == "DE" && $0.name == "Germany" })
        #expect(regions.allSatisfy { LocaleCodes.regions.contains($0.code) })
        #expect(languages.contains { $0.code == "en-US" && $0.name == "English (United States)" })
        #expect(languages.contains { $0.code == "de-DE" })
        #expect(languages.allSatisfy { LocaleCodes.isLanguageTag($0.code) && $0.code.utf8.count <= 12 })
        // A language without a region matches no consent document.
        #expect(!languages.contains { $0.code == "en" || $0.code == "zh-Hant" })
    }
}
