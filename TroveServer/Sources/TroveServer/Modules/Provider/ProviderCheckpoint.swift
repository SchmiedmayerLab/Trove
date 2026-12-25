//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import SQLKit


/// Durable progress of one connection: a single rolling `changes` row, and one `history` row per requested date range.
struct ProviderCheckpoint: Sendable {
    enum Purpose: String, Sendable { case changes, history }
    enum Status: String, Sendable { case ready, fetching, staged, complete, abandoned }

    /// Withings asks for at most one poll of a user every ten minutes. The interval also holds after an enrollment ended, until
    /// the study closes. Failures and load can lengthen it.
    static let changeInterval: TimeInterval = 900
    /// Applies when the feed has nothing to request, and while the connection waits for a new authorization. A new consent and
    /// a new authorization make the feed due at once.
    static let dailyInterval: TimeInterval = 86_400
    /// Each pass repeats a day of the previous one. This covers clock differences, groups dated ahead and late commits at
    /// the provider. Accepted versions are recognized and not stored again.
    static let changeOverlap: Int64 = 86_400
    /// The next page is requested once, within this time after the previous page was fetched. In every other case the pass
    /// starts again, because the pages can have shifted.
    static let maximumPageDelay: TimeInterval = 600
    /// How far a device clock can be ahead for its measurements to be found when a window is added.
    static let maximumClockLead: TimeInterval = 366 * 86_400

    let id: UUID
    let connectionID: UUID
    let purpose: Purpose
    let queryAsOf: Date
    let coverage: ProviderQueryCoverage
    let generation: Int64
    let status: Status
    let cursor: String?
    /// Until when the next page may be requested. The request for it clears this.
    let continueUntil: Date?
    let leaseID: UUID?
    let leaseUntil: Date?
    let acquiredAt: Date?
    let acquisitionFacts: ProviderAcquisitionFacts?
    let pageSequence: Int64
    let nextAttempt: Date
    let failureCount: Int
    let failureKind: ProviderAttemptFailure.Kind?
    /// The `lastupdate` value of the current pass, fixed until the pass completes.
    let changedSince: Int64?
    /// The provider time that the current pass covers, known from its first page.
    let resumeFrom: Int64?
    /// Everything the provider stored or changed up to this instant is accepted for the carried windows.
    let acceptedThrough: Date?

    var query: ProviderAcquisitionRequest.Query {
        get throws {
            if let changedSince {
                return .changes(since: changedSince)
            }
            guard let span = try coverage.span else { throw ProviderFailure.unavailable }
            return .history(span)
        }
    }

    /// The first page fixes the pass's cutoff and windows once it is staged; until then a retry begins the pass again.
    var beginsPass: Bool { purpose == .changes && cursor == nil && status != .staged }

    init(row: any SQLRow) throws {
        id = try row.decode(column: "id", as: UUID.self)
        connectionID = try row.decode(column: "connection_id", as: UUID.self)
        queryAsOf = try row.decode(column: "query_as_of", as: Date.self)
        generation = try row.decode(column: "generation", as: Int64.self)
        pageSequence = try row.decode(column: "page_sequence", as: Int64.self)
        changedSince = try row.decode(column: "changed_since", as: Int64?.self)
        guard let purpose = Purpose(rawValue: try row.decode(column: "purpose", as: String.self)),
              let status = Status(rawValue: try row.decode(column: "status", as: String.self)),
              generation > 0, pageSequence > 0, (purpose == .changes) == (changedSince != nil) else { throw ProviderFailure.unavailable }
        self.purpose = purpose
        self.status = status
        coverage = try ProviderSQL.decode(row.decode(column: "query_coverage", as: String.self), maximumBytes: ProviderQueryCoverage.maximumBytes)
        cursor = try row.decode(column: "cursor", as: String?.self)
        continueUntil = try row.decode(column: "continue_until", as: Date?.self)
        leaseID = try row.decode(column: "lease_id", as: UUID?.self)
        leaseUntil = try row.decode(column: "lease_until", as: Date?.self)
        acquiredAt = try row.decode(column: "acquired_at", as: Date?.self)
        acquisitionFacts = try row.decode(column: "acquisition_facts", as: String?.self).map { try ProviderSQL.decode($0, maximumBytes: 16_384) }
        nextAttempt = try row.decode(column: "next_attempt", as: Date.self)
        failureCount = try row.decode(column: "failure_count", as: Int.self)
        failureKind = try row.decode(column: "failure_kind", as: String?.self).map {
            guard let kind = ProviderAttemptFailure.Kind(rawValue: $0) else { throw ProviderFailure.unavailable }
            return kind
        }
        resumeFrom = try row.decode(column: "resume_from", as: Int64?.self)
        acceptedThrough = try row.decode(column: "accepted_through", as: Date?.self)
    }
}
