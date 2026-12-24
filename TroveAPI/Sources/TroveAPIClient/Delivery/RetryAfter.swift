//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation


/// Reads a `Retry-After` header given as delay seconds or as an HTTP date.
enum RetryAfter {
    /// One day at most, so a wrong header cannot park a record for longer.
    private static let maximumDelay: TimeInterval = 86_400

    static func deadline(_ value: String?, now: Date) -> Date? {
        guard let value, (1...128).contains(value.utf8.count) else {
            return nil
        }
        let latest = now.addingTimeInterval(maximumDelay)
        if value.utf8.allSatisfy({ (48...57).contains($0) }), let seconds = Double(value) {
            return min(latest, now.addingTimeInterval(seconds))
        }
        // An HTTP date has a year of four digits and always this length. A malformed header is ignored.
        guard value.utf8.count == 29 else {
            return nil
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        formatter.isLenient = false
        return formatter.date(from: value).map { min(latest, $0) }
    }
}
