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


struct CalendarDateTests {
    private static let zones = [
        "Pacific/Honolulu", "America/Los_Angeles", "America/Sao_Paulo", "UTC", "Europe/Berlin", "Asia/Kolkata", "Asia/Tokyo",
        "Pacific/Auckland", "Pacific/Kiritimati"
    ]

    /// 2018-11-04 has no midnight in America/Sao_Paulo; clocks also change on 2024-03-10, 2024-03-31 and 2024-11-03.
    private static let days = ["1990-05-10", "2000-02-29", "2018-11-04", "2024-03-10", "2024-03-31", "2024-11-03", "1999-12-31"]

    private static func instant(_ value: String) throws -> Date {
        try Date.ISO8601FormatStyle().parse(value)
    }

    @Test(arguments: zones, days)
    func everyHourOfADayReadsAsThatDay(zone: String, day: String) throws {
        let timeZone = try #require(TimeZone(identifier: zone))
        let date = try #require(CalendarDate(day))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        for hour in 0..<24 {
            let components = DateComponents(year: date.year, month: date.month, day: date.day, hour: hour, minute: 30)
            #expect(CalendarDate(try #require(calendar.date(from: components)), in: timeZone).description == day)
        }
        #expect(CalendarDate(try #require(date.noon(in: timeZone)), in: timeZone) == date)
        #expect(CalendarDate(try #require(date.start(in: timeZone)), in: timeZone) == date)
    }

    @Test
    func startInUTCIsMidnight() throws {
        let date = try #require(CalendarDate("2000-02-29"))
        #expect(date.start(in: .gmt) == (try Self.instant("2000-02-29T00:00:00Z")))
    }

    @Test
    func eveningInLosAngelesKeepsTheLocalDay() throws {
        let evening = try Self.instant("1990-05-11T03:00:00Z")
        #expect(CalendarDate(evening, in: try #require(TimeZone(identifier: "America/Los_Angeles"))).description == "1990-05-10")
        #expect(CalendarDate(evening, in: .gmt).description == "1990-05-11")
    }

    @Test(arguments: [
        "", "not a date", "17-08-2026", "2000-1-15", "2000-01-5", "2000-02-30", "1900-02-29", "2000-13-01", "2000-01-00",
        " 2000-01-15", "2000-01-15T00:00:00Z", "+2000-01-15", "2000-01-15-", "10000-01-01"
    ])
    func rejectsOtherForms(text: String) {
        #expect(CalendarDate(text) == nil)
    }

    @Test(arguments: [
        ("2008-05-10", "2026-05-09T23:59:59Z", 17), ("2008-05-10", "2026-05-10T00:00:00Z", 18),
        ("2024-02-29", "2027-02-28T23:59:59Z", 2), ("2024-02-29", "2027-03-01T00:00:00Z", 3)
    ])
    func ageCountsFromTheBirthdayInUTC(born: String, now: String, age: Int) throws {
        #expect(try #require(CalendarDate(born)).age(at: Self.instant(now)) == age)
    }
}
