// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import TroveAPITypes


enum ExportScopeTimestamp {
    private struct Receipt: Decodable {
        struct Scope: Decodable {
            let start: String?
            let end: String?
        }

        let scope: Scope?
    }

    static func input(_ value: String) throws -> Date {
        let codec = TroveDateTranscoder()
        // Normalize the offset before using the shared codec, whose parser has more restrictive offset handling.
        guard let exact = microseconds(value),
              let canonical = try? codec.encode(dateAtMicroseconds(exact)),
              let date = try? preserving(canonical, exact: exact) else {
            throw CLIError.invalidInput
        }
        return date
    }

    static func validateReceipt(_ body: Data) throws {
        let receipt = try JSONDecoder().decode(Receipt.self, from: body)
        for value in [receipt.scope?.start, receipt.scope?.end].compactMap({ $0 }) {
            guard let exact = microseconds(value) else { throw CLIError.requestFailed }
            _ = try preserving(value, exact: exact)
        }
    }

    private static func preserving(_ value: String, exact: Int64) throws -> Date {
        let codec = TroveDateTranscoder()
        guard let date = try? codec.decode(value), date == dateAtMicroseconds(exact),
              let canonical = try? codec.encode(date), microseconds(canonical) == exact else {
            throw CLIError.requestFailed
        }
        return date
    }

    private static func dateAtMicroseconds(_ microseconds: Int64) -> Date {
        Date(timeIntervalSinceReferenceDate: Double(microseconds) / 1_000_000)
    }

    private static func microseconds(_ value: String) -> Int64? {
        guard (20...32).contains(value.utf8.count) else {
            return nil
        }
        let pattern =
            #/([0-9]{4})-([0-9]{2})-([0-9]{2})[Tt]([0-9]{2}):([0-9]{2}):([0-9]{2})(?:\.([0-9]{1,6}))?([Zz]|[+-](?:[01][0-9]|2[0-3]):[0-5][0-9])/#
        guard let match = value.wholeMatch(of: pattern),
              let year = Int64(match.1), year > 0, let month = Int(match.2), (1...12).contains(month),
              let day = Int64(match.3), day > 0, let hour = Int64(match.4), hour < 24,
              let minute = Int64(match.5), minute < 60, let second = Int64(match.6), second < 60 else {
            return nil
        }
        let leapYear = year.isMultiple(of: 4) && (!year.isMultiple(of: 100) || year.isMultiple(of: 400))
        let monthLengths: [Int64] = [31, leapYear ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        guard day <= monthLengths[month - 1] else {
            return nil
        }

        let zone = match.8
        let offsetHours = Int64(zone.dropFirst().prefix(2)) ?? 0
        let offsetMinutes = Int64(zone.suffix(2)) ?? 0
        let offset = (offsetHours * 60 + offsetMinutes) * (zone.first == "-" ? -1 : 1)
        let fraction = match.7 ?? ""
        let paddedFraction = fraction + String(repeating: "0", count: 6 - fraction.count)
        guard let fractionalMicroseconds = Int64(paddedFraction) else {
            return nil
        }

        // Four-digit years keep this calculation within Int64, including the offset and fraction.
        let days = daysBeforeYear(year) - daysBeforeYear(2001) + monthLengths.prefix(month - 1).reduce(0, +) + day - 1
        let seconds = days * 86_400 + hour * 3_600 + (minute - offset) * 60 + second
        return seconds * 1_000_000 + fractionalMicroseconds
    }

    private static func daysBeforeYear(_ year: Int64) -> Int64 {
        let previous = year - 1
        return previous * 365 + previous / 4 - previous / 100 + previous / 400
    }
}
