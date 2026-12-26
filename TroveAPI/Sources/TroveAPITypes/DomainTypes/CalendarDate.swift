//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation


/// A Gregorian calendar date without a time or time zone, such as a date of birth. Its text form is `yyyy-MM-dd`.
public struct CalendarDate: Hashable, Sendable, CustomStringConvertible {
    public let year: Int
    public let month: Int
    public let day: Int

    public var description: String {
        String(format: "%04d-%02d-%02d", locale: Locale(identifier: "en_US_POSIX"), year, month, day)
    }

    /// The date a clock in `timeZone` shows at `instant`.
    public init(_ instant: Date, in timeZone: TimeZone) {
        let calendar = Self.calendar(in: timeZone)
        year = calendar.component(.year, from: instant)
        month = calendar.component(.month, from: instant)
        day = calendar.component(.day, from: instant)
    }

    /// Fails unless `text` is an existing date in the form `yyyy-MM-dd`.
    public init?(_ text: String) {
        let parts = text.split(separator: "-", omittingEmptySubsequences: false).compactMap { Int($0) }
        guard text.utf8.count == 10, parts.count == 3,
              let date = Self.calendar(in: .gmt).date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])) else {
            return nil
        }
        self.init(date, in: .gmt)
        // A normalized or differently written date, such as February 30 or a one-digit month, reads back differently.
        guard description == text else {
            return nil
        }
    }

    private static func calendar(in timeZone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }

    /// The first instant of this date in `timeZone`.
    public func start(in timeZone: TimeZone) -> Date? {
        let calendar = Self.calendar(in: timeZone)
        return calendar.date(from: DateComponents(year: year, month: month, day: day)).map(calendar.startOfDay)
    }

    /// Noon of this date in `timeZone`. Clocks change at night, so noon exists on those dates too.
    public func noon(in timeZone: TimeZone) -> Date? {
        Self.calendar(in: timeZone).date(from: DateComponents(year: year, month: month, day: day, hour: 12))
    }

    /// Whole years from this date of birth to the UTC date of `now`, so that the participant app and the server agree near
    /// a birthday wherever they run. A year counts once the birthday's month and day are reached, so a February 29
    /// birthday completes a year on March 1 in common years.
    public func age(at now: Date) -> Int {
        let today = Self(now, in: .gmt)
        return today.year - year - ((today.month, today.day) >= (month, day) ? 0 : 1)
    }
}
