//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import Testing
@testable import TroveServer


struct ParticipantAgeTests {
    private static func instant(_ value: String) throws -> Date {
        try #require(ISO8601DateFormatter().date(from: value))
    }

    private static func participant(born: String) throws -> Participant {
        Participant(
            identityProviderIssuer: "https://issuer.example",
            identityProviderId: "participant",
            firstName: "Test",
            lastName: "Participant",
            email: "participant@example.com",
            gender: .preferNotToState,
            dateOfBirth: try instant(born),
            region: "US",
            language: "en",
            phoneNumber: "+15555550100"
        )
    }

    /// A date of birth is stored as midnight UTC of its calendar day, so the birthday begins at midnight UTC.
    /// 2000-04-02 is the day daylight saving time began in America/Los_Angeles; a calendar in that zone would count the
    /// birthday from 16:00 UTC on April 1 and report 26 a day early.
    @Test(arguments: [
        ("2026-04-01T23:59:59Z", 25),
        ("2026-04-02T00:00:00Z", 26),
        ("2026-04-02T23:59:59Z", 26),
        ("2027-04-01T23:59:59Z", 26)
    ])
    func ageTurnsOverAtMidnightUTCOfTheBirthday(now: String, expected: Int) throws {
        let participant = try Self.participant(born: "2000-04-02T00:00:00Z")
        #expect(participant.age(at: try Self.instant(now)) == expected)
    }

    /// A February 29 birthday completes a year on March 1 in common years, never a day early.
    @Test(arguments: [
        ("2027-02-28T23:59:59Z", 2),
        ("2027-03-01T00:00:00Z", 3),
        ("2028-02-28T23:59:59Z", 3),
        ("2028-02-29T00:00:00Z", 4)
    ])
    func leapDayBirthdayCountsFromMarchFirstInCommonYears(now: String, expected: Int) throws {
        let participant = try Self.participant(born: "2024-02-29T00:00:00Z")
        #expect(participant.age(at: try Self.instant(now)) == expected)
    }

    /// A date before the date of birth gives a negative age, which every minimum-age rule refuses.
    @Test
    func instantBeforeBirthGivesANegativeAge() throws {
        let participant = try Self.participant(born: "2000-04-02T00:00:00Z")
        #expect(participant.age(at: try Self.instant("2000-04-01T00:00:00Z")) == -1)
    }
}
