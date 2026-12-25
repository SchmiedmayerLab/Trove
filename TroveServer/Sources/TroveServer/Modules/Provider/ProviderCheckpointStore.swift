//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import SQLKit


/// The feed and history rows of one connection. The caller holds the participant and registration locks for every change.
struct ProviderCheckpointStore {
    let connectionID: UUID
    let sql: any SQLDatabase

    /// Returns the checkpoints to their first page and deletes the staged bytes that were not accepted.
    /// The change feed keeps its start, so nothing between is skipped.
    /// An interrupted pass keeps its failure, so that a page which fails every time still backs off and stays visible.
    static func restart(
        _ checkpoints: SQLQueryString, now: Date, on sql: any SQLDatabase, keepsFailure: Bool = false
    ) async throws {
        let failure: SQLQueryString = keepsFailure ? "" : "failure_count = 0, failure_kind = NULL,"
        try await sql.raw("""
            DELETE FROM provider_staged_records WHERE event_id IS NULL
                AND checkpoint_id IN (SELECT id FROM provider_checkpoints WHERE \(checkpoints))
            """)
            .run()
        try await sql.raw("""
            UPDATE provider_checkpoints SET status = 'ready', cursor = NULL, next_cursor = NULL, continue_until = NULL, page_complete = \(bind: false),
                page_sequence = page_sequence + 1, resume_from = NULL, \(failure)
                next_attempt = \(bind: now), lease_id = NULL, lease_until = NULL, acquired_at = NULL, acquisition_facts = NULL
            WHERE \(checkpoints)
            """)
            .run()
    }

    /// Withings time from which a new feed asks for changes. It precedes the `since` of every window by the overlap.
    private static func start(_ now: Date) -> Int64 {
        Int64(now.timeIntervalSince1970.rounded(.down)) - ProviderCheckpoint.changeOverlap
    }

    /// Makes the participant's feeds due, so that a new consent does not wait for the next pass. The caller holds the
    /// participant lock.
    static func wake(participantID: UUID, now: Date, on sql: any SQLDatabase) async throws {
        try await sql.raw("""
            UPDATE provider_checkpoints SET next_attempt = \(bind: now) WHERE purpose = 'changes' AND next_attempt > \(bind: now)
                AND connection_id IN (SELECT id FROM provider_connections WHERE participant_id = \(bind: participantID))
            """)
            .run()
    }

    func feed() async throws -> ProviderCheckpoint? {
        try await sql.raw("""
            SELECT * FROM provider_checkpoints WHERE connection_id = \(bind: connectionID) AND purpose = 'changes'
            """)
            .first()
            .map(ProviderCheckpoint.init(row:))
    }

    func checkpoint(_ id: UUID) async throws -> ProviderCheckpoint {
        guard let row = try await sql.raw("""
            SELECT * FROM provider_checkpoints WHERE id = \(bind: id) AND connection_id = \(bind: connectionID)
            """)
            .first() else { throw ProviderFailure.fenced }
        return try .init(row: row)
    }

    func isDue(_ id: UUID, now: Date) async throws -> Bool {
        let due = try await sql.raw("""
            SELECT p.id FROM provider_checkpoints p WHERE p.id = \(bind: id) AND \(ProviderWorkerStore.isDue(now))
            """)
            .all()
        return !due.isEmpty
    }

    /// Creates the feed before its first use, so that even a failure before the first request has a row to live on.
    func ensureFeed(now: Date) async throws -> UUID {
        if let feed = try await feed() {
            return feed.id
        }
        return try await insert(.changes, coverage: .init(), changedSince: Self.start(now), now: now)
    }

    /// Begins a pass: sets its cutoff, carries what current consents demand and plans the history of added windows.
    /// A feed that carried nothing starts afresh, because the history of its first windows covers all time before.
    func begin(_ feed: ProviderCheckpoint, demands: [ProviderDemand], provider: ConnectedProvider, now: Date) async throws {
        let carried = try feed.coverage.carrying(demands, addedSince: now)
        try await sql.raw("""
            UPDATE provider_checkpoints SET query_as_of = \(bind: now), query_coverage = \(bind: carried.encoded) WHERE id = \(bind: feed.id)
            """)
            .run()
        if feed.coverage.selections.isEmpty {
            try await sql.raw("""
                UPDATE provider_checkpoints SET changed_since = \(bind: Self.start(now)), accepted_through = NULL WHERE id = \(bind: feed.id)
                """)
                .run()
        }
        let retained = try feed.coverage.carrying(demands)
        let added = carried.selections.filter { !retained.selections.contains($0) }
        for range in try ProviderQueryCoverage.history(of: added, from: provider.earliestMeasurement) {
            _ = try await insert(.history, coverage: range, changedSince: nil, now: now)
        }
    }

    /// A group whose window lost its last consent is not kept from here on, so the feed no longer carries that window.
    func drop(except demands: [ProviderDemand]) async throws {
        guard let feed = try await feed() else {
            return
        }
        let carried = try feed.coverage.carrying(demands)
        guard carried != feed.coverage else {
            return
        }
        try await sql.raw("UPDATE provider_checkpoints SET query_coverage = \(bind: carried.encoded) WHERE id = \(bind: feed.id)").run()
    }

    /// Without any consent the feed has nothing to request.
    func clear(_ feed: ProviderCheckpoint, now: Date) async throws {
        try await Self.restart("id = \(bind: feed.id)", now: now, on: sql)
        try await postpone(feed, now: now)
    }

    /// Nothing carried needs this range any more.
    func abandon(_ range: ProviderCheckpoint, now: Date) async throws {
        try await Self.restart("id = \(bind: range.id)", now: now, on: sql)
        try await sql.raw("UPDATE provider_checkpoints SET status = 'abandoned' WHERE id = \(bind: range.id)").run()
    }

    /// Checks once a day whether there is something to request again, for example a window that begins later.
    func postpone(_ checkpoint: ProviderCheckpoint, now: Date) async throws {
        try await sql.raw("""
            UPDATE provider_checkpoints SET next_attempt = \(bind: now.addingTimeInterval(ProviderCheckpoint.dailyInterval))
            WHERE id = \(bind: checkpoint.id)
            """)
            .run()
    }

    /// Replaces a range whose answer does not fit by its two halves. Returns false when it cannot be divided.
    func split(_ range: ProviderCheckpoint, now: Date) async throws -> Bool {
        guard let (newer, older) = try range.coverage.halves() else {
            return false
        }
        try await Self.restart("id = \(bind: range.id)", now: now, on: sql)
        try await sql.raw("""
            UPDATE provider_checkpoints SET query_coverage = \(bind: newer.encoded) WHERE id = \(bind: range.id)
            """)
            .run()
        _ = try await insert(.history, coverage: older, changedSince: nil, now: now, queryAsOf: range.queryAsOf)
        return true
    }

    /// Everything the provider stored or changed up to the returned instant is accepted for the demanded windows, from the
    /// time each was first carried. Nil until all are carried and a pass has completed.
    func acceptedThrough(_ demands: [ProviderDemand]) async throws -> Date? {
        guard !demands.isEmpty, let feed = try await feed(), try feed.coverage.carries(demands) else {
            return nil
        }
        return feed.acceptedThrough
    }

    /// The state of everything measured before the demanded windows were carried.
    func history(_ demands: [ProviderDemand]) async throws -> ProviderHistoryState? {
        guard !demands.isEmpty else {
            return nil
        }
        guard let feed = try await feed(), try feed.coverage.carries(demands) else {
            return .loading
        }
        let carried = try feed.coverage.carrying(demands)
        let open = try await sql.raw("""
            SELECT * FROM provider_checkpoints WHERE connection_id = \(bind: connectionID) AND purpose = 'history'
                AND status NOT IN ('complete', 'abandoned')
            """)
            .all()
            .map(ProviderCheckpoint.init(row:))
            .filter { try !$0.coverage.serving(carried).selections.isEmpty }
        return open.isEmpty ? .complete : (open.contains { $0.failureCount > 0 } ? .failing : .loading)
    }

    private func insert(
        _ purpose: ProviderCheckpoint.Purpose, coverage: ProviderQueryCoverage, changedSince: Int64?, now: Date, queryAsOf: Date? = nil
    ) async throws -> UUID {
        let id = UUID()
        try await sql.raw("""
            INSERT INTO provider_checkpoints (
                id, connection_id, purpose, query_as_of, changed_since, measured_before, query_coverage, next_attempt, failure_count,
                generation, status, page_complete, page_sequence, excluded_rows
            ) VALUES (
                \(bind: id), \(bind: connectionID), \(bind: purpose.rawValue), \(bind: queryAsOf ?? now), \(bind: changedSince),
                \(bind: coverage.span?.upperBound), \(bind: coverage.encoded), \(bind: now), 0, 1, 'ready', \(bind: false), 1, 0
            )
            """)
            .run()
        return id
    }
}
