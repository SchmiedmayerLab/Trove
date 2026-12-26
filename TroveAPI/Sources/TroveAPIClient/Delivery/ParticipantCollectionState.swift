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


/// Retained discovery. Local stops are stored separately.
private struct RetainedCollectionContent: Codable, Sendable {
    var plans: [Components.Schemas.ParticipantCollectionPlan]
    var hasDiscoveredEnrollments: Bool

    func snapshot(stopped: Set<UUID>, blocksAll: Bool) throws -> ParticipantCollectionSnapshot? {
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

    /// Every consent the retained plans name for these enrollments, including locally stopped ones.
    func consentIDs(of enrollments: Set<UUID>) -> Set<UUID> {
        Set(content.plans.filter { UUID(uuidString: $0.enrollmentId).map(enrollments.contains) == true }
            .flatMap(\.windows)
            .compactMap { UUID(uuidString: $0.consentId) })
    }

    /// Whether a durable local stop prevents work for this enrollment.
    public func isStopped(_ enrollmentID: UUID) -> Bool {
        blocksAll || stoppedEnrollmentIDs.contains(enrollmentID)
    }
}


extension DeliveryJournal where Contract == TroveDeliveryContract {
    static func readCollectionState(in database: DeliverySQLite, scope: DeliveryScope) throws -> ParticipantCollectionState {
        let rows = try database.query("""
            SELECT \(DeliveryJournalSchema.collectionRevisionSQL), collection_state.content,
                substr(collection_stop.content, 37)
            FROM collection_stop LEFT JOIN collection_state ON collection_state.id = collection_stop.id
            WHERE collection_stop.id = 1
            """) { statement in
            do {
                let decoder = JSONDecoder()
                let content: RetainedCollectionContent =
                    if sqlite3_column_type(statement, 1) == SQLITE_NULL {
                        .init(plans: [], hasDiscoveredEnrollments: false)
                    } else if (1...4_194_304).contains(sqlite3_column_bytes(statement, 1)) {
                        try decoder.decode(RetainedCollectionContent.self, from: DeliverySQLite.blob(statement, 1))
                    } else {
                        throw JournalError.corruptJournal
                    }
                let reservation = try DeliverySQLite.blob(statement, 2)
                guard reservation.count == DeliveryJournalSchema.stopReservationBytes - 36,
                      let flag = reservation.first, flag <= 1 else { throw JournalError.corruptJournal }
                let encodedStops = reservation.dropFirst().prefix { $0 != 0 }
                let stopped = try encodedStops.isEmpty ? [] : decoder.decode(Set<UUID>.self, from: encodedStops)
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
        let retained = try database.transaction {
            let current = try collectionState()
            guard current.revision == afterStops.revision else { throw JournalError.staleCollectionState }
            try storePlans(snapshot.plans, replacing: current)
            try Task.checkCancellation()
            return try collectionState()
        }
        try reclaimRetiredFiles()
        return retained
    }

    /// Ends the windows of the consents before this one at its adoption, until a refresh brings the new plan. Nothing
    /// measured from then on is read under them, and what was already queued is removed. The caller holds the transaction
    /// that removes the submission.
    func adoptConsent(_ receipt: Components.Schemas.ConsentRecordResponse) throws {
        let current = try collectionState()
        var plans = current.content.plans
        guard let version = receipt.acceptedEnrollmentVersion,
              let index = plans.firstIndex(where: { UUID(uuidString: $0.enrollmentId) == UUID(uuidString: receipt.enrollmentId) }),
              plans[index].stateVersion < version, let ended = plans[index].endingWindows(at: receipt) else {
            return
        }
        plans[index] = ended
        try storePlans(plans, replacing: current)
    }

    /// Replaces the plans together with the queued data that they no longer cover.
    private func storePlans(_ plans: [Components.Schemas.ParticipantCollectionPlan], replacing current: ParticipantCollectionState) throws {
        let previous = Dictionary(
            current.content.plans.flatMap(\.windows).map { ($0.consentId.lowercased(), $0.end) }, uniquingKeysWith: { first, _ in first }
        )
        var ends: [UUID: Date] = [:]
        for window in plans.flatMap(\.windows) {
            guard let id = UUID(uuidString: window.consentId), let end = window.end,
                  let known = previous[window.consentId.lowercased()], known.map({ end < $0 }) ?? true else { continue }
            ends[id] = end
        }
        try storeCollectionContent(
            .init(plans: plans, hasDiscoveredEnrollments: true), stopped: current.stoppedEnrollmentIDs, blocksAll: current.blocksAll
        )
        try removeData(after: ends)
    }

    /// Persist before attempting withdrawal over the network. A failed request does not restart collection.
    /// This does not delete queued data, change its consent IDs, or claim that server withdrawal succeeded.
    /// Queued data follows once a refresh shows the withdrawal the server confirmed.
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
    /// An ended enrollment keeps its accepted windows here until a closure or withdrawal stops it.
    public func collectionCheckpoint(
        for sourceID: UUID,
        state: ParticipantCollectionState,
        queryID: UUID? = nil
    ) throws -> Checkpoint {
        guard state.scope == scope else { throw JournalError.wrongScope }
        guard let snapshot = state.snapshot, !snapshot.acquisitionStreams.isEmpty || snapshot.permitsSensorKitAcquisition else {
            throw ParticipantCollectionSnapshot.CollectionError.collectionNotAuthorized
        }
        let checkpoint = try queryID.map { try self.checkpoint(for: sourceID, queryID: $0) } ?? self.checkpoint(for: sourceID)
        guard checkpoint.collectionRevision == state.revision else { throw JournalError.staleCollectionState }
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


extension Components.Schemas.ParticipantCollectionPlan {
    /// The plan after this consent as far as the device knows it: the earlier windows end, and what the new consent
    /// requests is unknown. Its window carries a placeholder identifier, so the real one still counts as unread.
    fileprivate func endingWindows(at receipt: Components.Schemas.ConsentRecordResponse) -> Self? {
        let adoption = receipt.createdAt
        guard var last = windows.last, last.revision < receipt.revision, last.start <= adoption, endsAt.map({ adoption < $0 }) ?? true else {
            return nil
        }
        last.end = adoption
        for index in last.requirements.indices {
            let requirement = last.requirements[index]
            last.requirements[index].end = max(requirement.start, min(requirement.end ?? adoption, adoption))
        }
        var plan = self
        plan.windows[windows.count - 1] = last
        plan.windows.append(.init(
            consentId: UUID().uuidString.lowercased(),
            publicationId: UUID().uuidString.lowercased(),
            revision: receipt.revision,
            start: adoption,
            end: endsAt,
            requirements: []
        ))
        plan.asOf = max(asOf, adoption)
        return plan
    }
}
