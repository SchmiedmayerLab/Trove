//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import CTroveDeliverySQLite
import Foundation
import TroveAPITypes


/// Retained discovery. Formats through 20 also stored stops in this value.
private struct RetainedCollectionContent: Codable, Sendable {
    var plans: [Components.Schemas.ParticipantCollectionPlan]
    var hasDiscoveredEnrollments: Bool
    var stoppedEnrollmentIDs: Set<UUID>

    func snapshot(stopped: Set<UUID>, blocksAll: Bool) throws -> ParticipantCollectionSnapshot? {
        guard stoppedEnrollmentIDs.count <= DeliveryJournalSchema.maximumStops else { throw DeliveryJournalError.capacityExceeded }
        guard hasDiscoveredEnrollments else {
            guard plans.isEmpty else { throw DeliveryJournalError.corruptJournal }
            return nil
        }
        let ids = try plans.map { plan in
            guard let id = UUID(uuidString: plan.enrollmentId) else { throw ParticipantCollectionSnapshot.CollectionError.invalidPlan }
            return id
        }
        // Validate the complete stored value, including plans excluded by a local stop.
        _ = try ParticipantCollectionSnapshot(plans: plans, enrollmentIDs: ids)
        let eligible = zip(plans, ids).filter { !blocksAll && !stopped.contains($0.1) }
        return try ParticipantCollectionSnapshot(plans: eligible.map(\.0), enrollmentIDs: eligible.map(\.1))
    }
}


/// An account-bound local observation. Only the journal can create its revision token.
/// Nil snapshot means that no complete server discovery has been retained yet.
public struct ParticipantCollectionState: Sendable {
    /// Display-only retained settings, including locally stopped plans. Collection must use `snapshot`.
    public struct Collection: Sendable, Identifiable {
        public let plan: Components.Schemas.ParticipantCollectionPlan
        public let isStopped: Bool
        public var id: String { plan.enrollmentId }

        public init(plan: Components.Schemas.ParticipantCollectionPlan, isStopped: Bool) {
            self.plan = plan
            self.isStopped = isStopped
        }
    }

    public let snapshot: ParticipantCollectionSnapshot?
    public let stoppedEnrollmentIDs: Set<UUID>
    let scope: DeliveryScope
    let revision: UUID?
    fileprivate let content: RetainedCollectionContent
    let blocksAll: Bool

    /// Restores the study names from accepted publications without a profile or network request.
    public var collections: [Collection] {
        content.plans.map { plan in
            Collection(plan: plan, isStopped: UUID(uuidString: plan.enrollmentId).map(isStopped) == true)
        }
    }

    /// Whether a durable local stop prevents work for this enrollment.
    public func isStopped(_ enrollmentID: UUID) -> Bool {
        blocksAll || stoppedEnrollmentIDs.contains(enrollmentID)
    }
}


extension DeliveryJournal where Contract == TroveDeliveryContract {
    static func readCollectionState(
        in database: DeliverySQLite, scope: DeliveryScope, omissionOnly: Bool = false
    ) throws -> ParticipantCollectionState {
        // The omission-only journal stores every stop in collection_state. Its reservation starts empty.
        let reservationTable = omissionOnly
            ? "(SELECT 1 AS id, zeroblob(\(DeliveryJournalSchema.stopReservationBytes)) AS content) AS collection_stop"
            : "collection_stop"
        let rows = try database.query("""
            SELECT \(DeliveryJournalSchema.collectionRevisionSQL), collection_state.content,
                substr(collection_stop.content, 37)
            FROM \(reservationTable) LEFT JOIN collection_state ON collection_state.id = collection_stop.id
            WHERE collection_stop.id = 1
            """) { statement in
            do {
                let decoder = JSONDecoder()
                let content: RetainedCollectionContent =
                    if sqlite3_column_type(statement, 1) == SQLITE_NULL {
                        .init(plans: [], hasDiscoveredEnrollments: false, stoppedEnrollmentIDs: [])
                    } else if (1...4_194_304).contains(sqlite3_column_bytes(statement, 1)) {
                        try decoder.decode(RetainedCollectionContent.self, from: DeliverySQLite.blob(statement, 1))
                    } else {
                        throw JournalError.corruptJournal
                    }
                let reservation = try DeliverySQLite.blob(statement, 2)
                guard reservation.count == DeliveryJournalSchema.stopReservationBytes - 36,
                      let flag = reservation.first, flag <= 1 else { throw JournalError.corruptJournal }
                let encodedStops = reservation.dropFirst().prefix { $0 != 0 }
                let durableStops = try encodedStops.isEmpty ? [] : decoder.decode(Set<UUID>.self, from: encodedStops)
                let stopped = content.stoppedEnrollmentIDs.union(durableStops)
                guard stopped.count <= DeliveryJournalSchema.maximumStops else { throw JournalError.corruptJournal }
                return ParticipantCollectionState(
                    snapshot: try content.snapshot(stopped: stopped, blocksAll: flag == 1),
                    stoppedEnrollmentIDs: stopped,
                    scope: scope,
                    revision: sqlite3_column_type(statement, 0) == SQLITE_NULL ? nil : try Self.identifier(statement, 0),
                    content: content,
                    blocksAll: flag == 1
                )
            } catch {
                throw JournalError.corruptJournal
            }
        }
        guard let state = rows.first else { throw JournalError.corruptJournal }
        return state
    }

    /// Restores accepted collection authority without consulting a clock, token endpoint or network.
    /// Account/backend scope is checked when opening the journal; upload authorization remains server-owned.
    public func collectionState() throws -> ParticipantCollectionState {
        try Self.readCollectionState(in: database, scope: scope)
    }

    /// Capture `expected` before fetching the complete enrollment set and every plan. A partial or failed
    /// discovery must not call this method. Late responses cannot undo a local stop or a newer refresh.
    @discardableResult
    public func retainCollectionSnapshot(
        _ snapshot: ParticipantCollectionSnapshot,
        replacing expected: ParticipantCollectionState
    ) throws -> ParticipantCollectionState {
        try Task.checkCancellation()
        guard expected.scope == scope else { throw JournalError.wrongScope }
        guard snapshot.reconciliationExpiresAt == nil else { throw JournalError.invalidConfiguration }
        // Commit known stops before attempting to replace the variable-size plans.
        let afterStops = try database.transaction {
            let current = try collectionState()
            guard current.revision == expected.revision else { throw JournalError.staleCollectionState }
            try validateCollectionSuccessor(snapshot.plans, previous: current.content.plans)
            let incoming = Set(snapshot.plans.compactMap { UUID(uuidString: $0.enrollmentId) })
            var stops: Set<UUID> = []
            for previous in current.content.plans {
                guard let id = UUID(uuidString: previous.enrollmentId) else { throw JournalError.corruptJournal }
                if !incoming.contains(id) || (!previous.windows.isEmpty &&
                    snapshot.plans.contains(where: { UUID(uuidString: $0.enrollmentId) == id && $0.windows.isEmpty })) {
                    stops.insert(id)
                }
            }
            return try persistCollectionStops(stops, current: current)
        }
        return try database.transaction {
            let current = try collectionState()
            guard current.revision == afterStops.revision else { throw JournalError.staleCollectionState }
            let content = RetainedCollectionContent(
                plans: snapshot.plans, hasDiscoveredEnrollments: true, stoppedEnrollmentIDs: current.content.stoppedEnrollmentIDs
            )
            try storeCollectionContent(content, stopped: current.stoppedEnrollmentIDs, blocksAll: current.blocksAll)
            try Task.checkCancellation()
            return try collectionState()
        }
    }

    /// Persist before attempting withdrawal over the network. A failed request does not restart collection.
    /// This does not delete queued data, change its consent IDs, or claim that server withdrawal succeeded.
    @discardableResult
    public func stopCollection(for enrollmentID: UUID) throws -> ParticipantCollectionState {
        try stopCollection(for: [enrollmentID], replacing: nil)
    }

    /// A confirmed closure or withdrawal stays terminal even if another refresh changed the plans.
    /// Report a stale observation after recording the stop so its other plans cannot be retained.
    func stopCollection(
        for enrollmentIDs: Set<UUID>,
        replacing expected: ParticipantCollectionState?,
        confirmedTerminal: Bool = false
    ) throws -> ParticipantCollectionState {
        try Task.checkCancellation()
        if let expected, expected.scope != scope { throw JournalError.wrongScope }
        let (updated, stale) = try database.transaction {
            let current = try collectionState()
            let stale = expected.map { current.revision != $0.revision } ?? false
            if stale && !confirmedTerminal {
                return (current, stale)
            }
            return (try persistCollectionStops(enrollmentIDs, current: current), stale)
        }
        guard !stale else { throw JournalError.staleCollectionState }
        return updated
    }

    private func persistCollectionStops(_ enrollmentIDs: Set<UUID>, current: ParticipantCollectionState) throws -> ParticipantCollectionState {
        guard !current.blocksAll, !enrollmentIDs.isSubset(of: current.stoppedEnrollmentIDs) else {
            return current
        }
        let stopped = current.stoppedEnrollmentIDs.union(enrollmentIDs)
        let overflow = stopped.count > DeliveryJournalSchema.maximumStops
        // If the bounded history is exhausted, stop all collection and task reopening for this account.
        // Keep the IDs already recorded so the reservation never shrinks.
        var bytes = Data(UUID().uuidString.lowercased().utf8)
        bytes.append(overflow ? 1 : 0)
        bytes.append(try JSONEncoder().encode(overflow ? current.stoppedEnrollmentIDs : stopped))
        guard bytes.count <= DeliveryJournalSchema.stopReservationBytes else { throw JournalError.corruptJournal }
        try database.writeCollectionStopReservation(bytes)
        return try collectionState()
    }

    /// Bind a query to the retained authority used for filtering its outputs. `stage` compares this
    /// checkpoint inside its transaction, so another connection's withdrawal also invalidates the pass.
    /// Historical requirements authorize deletion processing, not collection of new samples.
    public func collectionCheckpoint(
        for sourceID: UUID,
        state: ParticipantCollectionState,
        queryID: UUID? = nil,
        at now: Date = .now
    ) throws -> Checkpoint {
        guard state.scope == scope else { throw JournalError.wrongScope }
        guard let active = try state.snapshot?.active(at: now), !active.retainedStreams.isEmpty || active.permitsSensorKitAcquisition else {
            throw ParticipantCollectionSnapshot.CollectionError.collectionNotAuthorized
        }
        var checkpoint = try queryID.map { try self.checkpoint(for: sourceID, queryID: $0) } ?? self.checkpoint(for: sourceID)
        guard checkpoint.collectionRevision == state.revision else { throw JournalError.staleCollectionState }
        checkpoint.acquisitionDeadline = active.acquisitionDeadline
        return checkpoint
    }

    private func storeCollectionContent(_ content: RetainedCollectionContent, stopped: Set<UUID>, blocksAll: Bool) throws {
        _ = try content.snapshot(stopped: stopped, blocksAll: blocksAll)
        let bytes = try JSONEncoder().encode(content)
        guard bytes.count <= 4_194_304 else { throw JournalError.capacityExceeded }
        let revision = UUID().uuidString.lowercased()
        try database.execute(
            """
            INSERT OR REPLACE INTO collection_state(id, revision, content) VALUES (1, ?, ?)
            """, [.text(revision), .blob(bytes)]
        )
        try database.writeCollectionStopReservation(Data(revision.utf8))
        try checkByteLimit()
    }

    private func validateCollectionSuccessor(
        _ incoming: [Components.Schemas.ParticipantCollectionPlan], previous: [Components.Schemas.ParticipantCollectionPlan]
    ) throws {
        for old in previous {
            guard let next = incoming.first(where: { UUID(uuidString: $0.enrollmentId) == UUID(uuidString: old.enrollmentId) }) else { continue }
            guard UUID(uuidString: next.studyId) == UUID(uuidString: old.studyId), next.endsAt == old.endsAt,
                  next.stateVersion >= old.stateVersion, next.asOf >= old.asOf,
                  next.stateVersion != old.stateVersion || next.windows == old.windows else { throw JournalError.staleCollectionState }
        }
    }
}
