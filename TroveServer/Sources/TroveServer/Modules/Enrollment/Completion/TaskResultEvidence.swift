// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import TroveAPIServer


/// Rules for linking the exact response as this occurrence's completed output. They run before the pair rules and the validator.
enum TaskResultEvidence {
    private struct Instant: Comparable {
        let second: Date
        let fraction: String

        static func < (lhs: Self, rhs: Self) -> Bool {
            lhs.second == rhs.second ? lhs.fraction < rhs.fraction : lhs.second < rhs.second
        }

        static func significantDigits(_ digits: Substring) -> String {
            digits.lastIndex(where: { $0 != "0" }).map { String(digits[...$0]) } ?? ""
        }

        func compare(to clock: Date, offsetByWholeSeconds: TimeInterval = 0) -> ComparisonResult {
            // Shift the whole second without rounding the fractional part of the clock.
            let clockSecond = clock.flooredToSecond.addingTimeInterval(offsetByWholeSeconds)
            guard second == clockSecond else {
                return second.compare(clockSecond)
            }
            guard let lastDigit = fraction.utf8.last else {
                return clock == clock.flooredToSecond ? .orderedSame : .orderedAscending
            }
            let remainder = clock.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1)
            // A binary64 fraction can need up to 1,074 decimal places. Preserve the clock's exact fractional value.
            let digits = String(format: "%.1074f", abs(remainder)).dropFirst(2)
            let clockFraction = Self.significantDigits(digits)
            if remainder >= 0 {
                return fraction.compare(clockFraction, options: .literal)
            }
            // Before the reference date, compare distances back from the next second in reverse order.
            let nines = UInt8(ascii: "9") + UInt8(ascii: "0")
            let complement = fraction.utf8.dropLast().map { nines - $0 } + [nines + 1 - lastDigit]
            return clockFraction.compare(String(decoding: complement, as: UTF8.self), options: .literal)
        }
    }

    static let tooLarge = ServerError(
        status: .contentTooLarge, title: "Task Response Too Large", detail: "The response exceeds the admission size limit"
    )

    /// Server times differ between replicas and clients by a bounded amount; an authored time further ahead is refused.
    static let clockTolerance: TimeInterval = 300
    static let futureOutcome = ServerError.conflict("Retry when server time reaches the recorded task outcome time")
    static let deviceTimeBeyondCeiling = ServerError.conflict("The device time lies too far after server time")
    static let invalidOutput = ServerError(
        status: .unprocessableContent,
        title: "Invalid task output",
        detail: "The response subject, authored time or modifier extensions do not match"
    )

    /// Checks the subject and the authored time, and returns the authored time as submitted.
    /// - Parameter now: When given, the authored time must not lie more than ``clockTolerance`` after it.
    @discardableResult
    static func check(
        _ response: Data, opens: Date, cutoff: Date?, subjectSystem: String, subjectValue: String, now: Date? = nil
    ) throws -> String {
        try preflight(response, opens: opens, cutoff: cutoff, subject: (subjectSystem, subjectValue), now: now).get()
    }

    /// Refuses an authored time beyond the skew ceiling before a session-start retry can mask it.
    /// The caller handles the remaining validation result after checking the pending session.
    static func preflight(
        _ response: Data, opens: Date, cutoff: Date?, subject: (system: String, value: String), now: Date?
    ) throws -> Result<String, any Error> {
        let resource = (try? JSONSerialization.jsonObject(with: response)) as? [String: Any]
        let authored = resource?["authored"] as? String
        let recorded = authored.flatMap(instant)
        if let recorded, let now {
            try requireWithinCeiling(recorded, at: now, refusal: invalidOutput)
        }
        return Result {
            // A modifier extension changes the meaning of the response.
            guard let resource, resource["modifierExtension"] == nil,
                matchesSubject(resource["subject"], subject: subject),
                let authored, let recorded,
                let start = try instant(TroveDateTranscoder().encode(opens)), start <= recorded else {
                throw invalidOutput
            }
            if let cutoff {
                guard let end = try instant(TroveDateTranscoder().encode(cutoff)), recorded < end else { throw invalidOutput }
            }
            return authored
        }
    }

    static func matchesSubject(_ reference: Any?, subject: (system: String, value: String)) -> Bool {
        guard let patient = reference as? [String: Any], Set(patient.keys) == ["type", "identifier"],
              patient["type"] as? String == "Patient", let identifier = patient["identifier"] as? [String: String] else {
            return false
        }
        return identifier == ["system": subject.system, "value": subject.value]
    }

    private static func requireWithinCeiling(_ recorded: Instant, at now: Date, refusal: ServerError) throws {
        guard recorded.compare(to: now, offsetByWholeSeconds: clockTolerance) != .orderedDescending else { throw refusal }
    }

    static func requireWithinCeiling(_ declaredTime: String, at now: Date, refusal: ServerError) throws {
        guard let recorded = instant(declaredTime) else { throw ServerError.invalidRequestBody }
        try requireWithinCeiling(recorded, at: now, refusal: refusal)
    }

    static func requireReached(_ declaredTime: String, at now: Date, refusal: ServerError = futureOutcome) throws {
        guard let recorded = instant(declaredTime) else { throw ServerError.invalidRequestBody }
        guard recorded.compare(to: now) != .orderedDescending else { throw refusal }
    }

    static func requireOutsidePauses(_ declaredTime: String, pauses: [Range<Date>], refusal: ServerError) throws {
        guard !pauses.isEmpty else {
            return
        }
        guard let recorded = instant(declaredTime) else { throw ServerError.invalidRequestBody }
        // Database endpoints have microsecond precision. Compare their canonical decimals with the exact declared time.
        let transcoder = TroveDateTranscoder()
        for pause in pauses {
            guard let start = try instant(transcoder.encode(pause.lowerBound)),
                  let end = try instant(transcoder.encode(pause.upperBound)) else {
                throw ServerError.unexpectedError
            }
            if start <= recorded, recorded < end {
                throw refusal
            }
        }
    }

    private static func instant(_ value: String) -> Instant? {
        let date = /([0-9]{4})-([0-9]{2})-([0-9]{2})/
        let time = /T([01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9](\.[0-9]+)?(Z|[+-]([01][0-9]|2[0-3]):[0-5][0-9])/
        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = .gmt
        guard let day = value.prefix(10).wholeMatch(of: date),
              let year = Int(day.1), year > 0, let month = Int(day.2), let number = Int(day.3),
              let clock = value.dropFirst(10).wholeMatch(of: time),
              DateComponents(year: year, month: month, day: number).isValidDate(in: calendar),
              let second = try? Date.ISO8601FormatStyle().parse(String(value.prefix(19)) + clock.3) else {
            return nil
        }
        let digits = clock.2?.dropFirst() ?? ""
        return .init(second: second, fraction: Instant.significantDigits(digits))
    }
}
