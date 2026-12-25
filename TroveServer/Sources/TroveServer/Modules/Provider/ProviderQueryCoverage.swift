//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import TroveAPITypes


/// The measurement windows of one checkpoint. The change feed carries windows; a history range requests them.
/// `since` is the instant from which the feed carries the window, so the window's history is everything stored before it.
/// A history range serves a window only for the exact `since` it was made for.
struct ProviderQueryCoverage: Codable, Equatable, Sendable {
    struct Selection: Codable, Equatable, Sendable {
        let sourceToken: String
        let profile: String
        let start: String
        let end: String
        let since: String

        var window: Range<Date> {
            get throws {
                let codec = TroveDateTranscoder()
                let lower = try codec.decode(start), upper = try codec.decode(end)
                guard lower < upper else { throw ProviderFailure.unavailable }
                return lower..<upper
            }
        }

        init(sourceToken: String, profile: String, window: Range<Date>, since: String) throws {
            let codec = TroveDateTranscoder()
            self.sourceToken = sourceToken
            self.profile = profile
            self.since = since
            start = try codec.encode(window.lowerBound)
            end = try codec.encode(window.upperBound)
        }

        func narrowed(to range: Range<Date>) throws -> Self? {
            let window = try self.window.clamped(to: range)
            return window.isEmpty ? nil : try .init(sourceToken: sourceToken, profile: profile, window: window, since: since)
        }

        func serves(_ other: Self) throws -> Bool {
            try sourceToken == other.sourceToken && profile == other.profile && since == other.since && window.overlaps(other.window)
        }
    }

    static let maximumBytes = 1_048_576
    let selections: [Selection]

    var encoded: String { get throws { try ProviderSQL.encode(self, maximumBytes: Self.maximumBytes) } }

    /// The measurement times from the first to the last window.
    var span: Range<Date>? {
        get throws {
            let windows = try selections.map { try $0.window }
            guard let lower = windows.map(\.lowerBound).min(), let upper = windows.map(\.upperBound).max() else {
                return nil
            }
            return lower..<upper
        }
    }

    init(selections: [Selection] = []) { self.selections = selections }

    /// The demanded part of these windows. Demanded windows that are not carried yet are added when `since` is given.
    func carrying(_ demands: [ProviderDemand], addedSince since: Date? = nil) throws -> Self {
        let added = try since.map { try TroveDateTranscoder().encode($0) }
        var result: [Selection] = []
        for stream in Set(demands.map(\.stream)).sorted() {
            let carried = try selections
                .filter { $0.sourceToken == stream.sourceToken && $0.profile == stream.profile }
                .map { (window: try $0.window, since: $0.since) }
                .sorted { $0.window.lowerBound < $1.window.lowerBound }
            func append(_ window: Range<Date>, since: String) throws {
                result.append(try .init(sourceToken: stream.sourceToken, profile: stream.profile, window: window, since: since))
            }
            for range in ProviderDemandStore.windows(demands.filter { $0.stream == stream }) {
                var start = range.lowerBound
                for piece in carried where piece.window.overlaps(range) {
                    if let added, start < piece.window.lowerBound { try append(start..<piece.window.lowerBound, since: added) }
                    let window = piece.window.clamped(to: range)
                    try append(window, since: piece.since)
                    start = window.upperBound
                }
                if let added, start < range.upperBound { try append(start..<range.upperBound, since: added) }
            }
        }
        guard result.count <= ProviderDemandStore.maximumDemands else { throw ProviderFailure.capacityExceeded }
        return .init(selections: result)
    }

    /// Whether every demanded window is carried completely.
    func carries(_ demands: [ProviderDemand]) throws -> Bool {
        let probe = Date(timeIntervalSince1970: 0)
        return try carrying(demands, addedSince: probe) == carrying(demands)
    }

    /// The parts of these windows that serve one of the given carried windows.
    func serving(_ carried: Self) throws -> Self {
        .init(selections: try selections.flatMap { requested in
            try carried.selections.filter { try requested.serves($0) }.compactMap { try requested.narrowed(to: $0.window) }
        })
    }

    func intersecting(_ demands: [ProviderDemand]) throws -> [ProviderDemand] {
        var result: [ProviderDemand] = []
        for demand in demands {
            for selection in selections where selection.sourceToken == demand.sourceToken && selection.profile == demand.profile {
                let window = try selection.window.clamped(to: demand.start..<demand.end)
                guard !window.isEmpty else { continue }
                result.append(try demand.narrowed(to: window))
                guard result.count <= ProviderDemandStore.maximumDemands else { throw ProviderFailure.capacityExceeded }
            }
        }
        return result
    }
}


extension ProviderQueryCoverage {
    /// The history of windows that the feed starts to carry, as ranges in which the same windows need it, newest first.
    /// It includes later measurement times, because a device whose clock is ahead can have stored them before.
    static func history(of added: [Selection], from floor: Date) throws -> [Self] {
        let codec = TroveDateTranscoder()
        let past = try added.compactMap { selection -> Selection? in
            let since = try codec.decode(selection.since)
            return floor < since ? try selection.narrowed(to: floor..<since.addingTimeInterval(ProviderCheckpoint.maximumClockLead)) : nil
        }
        let bounds = try Set(past.flatMap { [try $0.window.lowerBound, try $0.window.upperBound] }).sorted()
        return try zip(bounds, bounds.dropFirst())
            .map { lower, upper in Self(selections: try past.compactMap { try $0.narrowed(to: lower..<upper) }) }
            .filter { !$0.selections.isEmpty }
            .reversed()
    }

    /// The newer and the older half, divided at a whole second, or nil when the range cannot be divided any further.
    func halves() throws -> (newer: Self, older: Self)? {
        guard let span = try span else {
            return nil
        }
        let lower = span.lowerBound.timeIntervalSince1970, upper = span.upperBound.timeIntervalSince1970
        let middle = Date(timeIntervalSince1970: ((lower + upper) / 2).rounded(.down))
        guard span.lowerBound < middle, middle < span.upperBound else {
            return nil
        }
        return (
            .init(selections: try selections.compactMap { try $0.narrowed(to: middle..<span.upperBound) }),
            .init(selections: try selections.compactMap { try $0.narrowed(to: span.lowerBound..<middle) })
        )
    }
}
