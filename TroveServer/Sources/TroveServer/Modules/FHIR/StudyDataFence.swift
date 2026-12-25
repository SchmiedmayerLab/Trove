//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation
import SQLKit


/// Internal evidence captured under the caller's transaction. It is usable only while that
/// transaction holds its locks, and is not a substitute for researcher authorization or audit.
struct StudyDataFence: Sendable {
    struct Grant: Sendable {
        let id: UUID
        let nodeID: UUID
        let enrollmentID: UUID
        let consentID: UUID
        let publicationID: UUID
        let revision: Int

        init(row: any SQLRow) throws {
            id = try row.decode(column: "id", as: UUID.self)
            nodeID = try row.decode(column: "node_id", as: UUID.self)
            enrollmentID = try row.decode(column: "enrollment_id", as: UUID.self)
            consentID = try row.decode(column: "consent_id", as: UUID.self)
            publicationID = try row.decode(column: "publication_id", as: UUID.self)
            revision = try row.decode(column: "revision", as: Int.self)
        }
    }

    struct EnrollmentSnapshot: Sendable {
        let id: UUID
        let endsAt: Date?
        /// Known where the enrollment is read for a capture.
        var stateVersion: Int64?
    }

    let page: StudyDataQuery.Page
    let grants: [Grant]
    let enrollments: [EnrollmentSnapshot]
}


extension StudyDataQuery {
    struct CaptureOwners: Sendable {
        fileprivate let studyID: UUID
        fileprivate let scope: ExportScope
        fileprivate let sql: any SQLDatabase
        fileprivate let participantCount: Int

        /// Resolve only the owners on this capture page. Verification and the held locks
        /// keep the selected enrollments and their ends stable until the transaction seals.
        func snapshots(for members: [(enrollment: UUID, participant: UUID)]) async throws -> [UUID: StudyDataFence.EnrollmentSnapshot] {
            let ids = Set(members.map { $0.enrollment })
            guard !ids.isEmpty else {
                return [:]
            }
            let selection = StudyDataQuery.captureOwnerSelection(studyID: studyID, scope: scope)
            let rows = try await sql.raw("""
                SELECT e.id, e.participant_id, e.ends_at, e.state_version FROM enrollments e
                WHERE \(selection) AND e.id IN (\(binds: Array(ids)))
                """)
                .all()
            let owners = try Dictionary(uniqueKeysWithValues: rows.map { row in
                let id = try row.decode(column: "id", as: UUID.self)
                let participant = try row.decode(column: "participant_id", as: UUID.self)
                let end = try row.decode(column: "ends_at", as: Date?.self)
                let version = try row.decode(column: "state_version", as: Int64.self)
                return (id, (participant, StudyDataFence.EnrollmentSnapshot(id: id, endsAt: end, stateVersion: version)))
            })
            guard members.allSatisfy({ owners[$0.enrollment]?.0 == $0.participant }) else {
                throw ServerError.conflict("Study data changed; retry the same request")
            }
            return owners.mapValues { $0.1 }
        }
    }

    private struct CaptureOwner: Equatable {
        let id: UUID
        let participantID: UUID?

        init(row: any SQLRow) throws {
            id = try row.decode(column: "id", as: UUID.self)
            participantID = try row.decode(column: "participant_id", as: UUID?.self)
        }
    }

    private static var changedCaptureOwners: ServerError {
        .conflict("Study enrollment changed; retry the same request")
    }

    private static var changedPage: ServerError {
        .conflict("Study data changed; restart from the first page")
    }

    private static func captureOwnerSelection(studyID: UUID, scope: ExportScope) -> SQLQueryString {
        "e.study_id = \(bind: studyID) AND e.withdrawn_at IS NULL AND \(scope.subjectPredicate(column: "e.id"))"
    }

    private static func captureOwnerPage(_ cursor: String, on sql: any SQLDatabase) async throws -> [CaptureOwner] {
        try await sql.raw("FETCH FORWARD 128 FROM \(ident: cursor)").all().map(CaptureOwner.init(row:))
    }

    /// Grants whose consent and publication still match, joined to the `eligible` outputs, ending in an open WHERE clause.
    private static func liveGrants(studyID: UUID) -> SQLQueryString {
        """
        study_data_grants g
        JOIN eligible e ON e.node_id = g.node_id AND e.enrollment_id = g.enrollment_id
        JOIN enrollment_consents c ON c.id = g.consent_id AND c.enrollment_id = e.enrollment_id AND c.revision = g.revision
        JOIN published_studies p ON p.id = g.publication_id AND p.study_id = g.study_id AND p.revision = g.revision
        WHERE g.study_id = \(bind: studyID)
        """
    }

    /// Never refill a captured page after locking: replacement candidates could have owners
    /// outside the lock set. Changed eligibility requires a new page and transaction instead.
    /// Keep these locks through projection and committed disclosure intent before releasing data.
    func fence(
        _ page: Page, studyID: UUID, versions: Versions = .current, tasks: [TaskExportMember] = [], subjectOwners: [UUID: UUID] = [:]
    ) async throws -> StudyDataFence {
        guard database.inTransaction else { throw AuditError.transactionRequired }
        guard let sql = database as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
        let ids = page.outputs.map(\.nodeID)
        guard ids.count <= Self.maximumPageOutputs, Set(ids).count == ids.count,
              page.nextBefore == nil || page.nextBefore == ids.last else { throw ServerError.unexpectedError }
        guard !ids.isEmpty || !tasks.isEmpty || !subjectOwners.isEmpty else {
            return .init(page: page, grants: [], enrollments: [])
        }

        let enrollments = try await lockEnrollments(for: page, studyID: studyID, tasks: tasks, subjectOwners: subjectOwners)
        guard !ids.isEmpty else {
            return .init(page: page, grants: [], enrollments: enrollments)
        }
        // Keyed by the page's nodes, so neither query computes the study's complete eligible set.
        let selected = page.filter?.predicate(on: sql) ?? "TRUE"
        let eligible = Self.eligibleOutputs(studyID: studyID, versions: versions, on: sql, matching: "\(selected) AND n.id IN (\(binds: ids))")
        let current = try await Self.outputs(eligible, on: sql)
        guard current == page.outputs else { throw Self.changedPage }
        let grants = try await exactGrants(studyID: studyID, matching: "g.node_id IN (\(binds: ids))", eligible: eligible, on: sql)
        guard Set(grants.map(\.nodeID)) == Set(ids) else { throw Self.changedPage }
        return .init(page: page, grants: grants, enrollments: enrollments)
    }

    /// Includes eligible enrollments without occurrences or grants. A PostgreSQL cursor
    /// walks one candidate snapshot in participant order first, then in enrollment order.
    func lockCaptureOwners(studyID: UUID, scope: ExportScope) async throws -> CaptureOwners {
        guard database.inTransaction, let sql = database as? any SQLDatabase else { throw AuditError.transactionRequired }
        if sql.dialect.name == "sqlite" {
            // SQLite's writer lock protects the entire selection, including enrollments inserted later.
            try await sql.raw("UPDATE participants SET id = id WHERE FALSE").run()
            try await scope.validateCaptureSubjects(studyID: studyID, on: sql)
            return .init(studyID: studyID, scope: scope, sql: sql, participantCount: 0)
        }
        guard sql.dialect.name == "postgresql" else { throw AuditError.unsupportedDatabase }
        let selection = Self.captureOwnerSelection(studyID: studyID, scope: scope)
        try await sql.raw("""
            DECLARE capture_owners SCROLL CURSOR FOR
            WITH owners AS (SELECT e.id, e.participant_id FROM enrollments e WHERE \(selection))
            SELECT 0 AS phase, participant_id AS id, NULL::uuid AS participant_id FROM owners
            UNION ALL
            SELECT 1 AS phase, id, participant_id FROM owners
            ORDER BY phase, id
            """)
            .run()
        let repository = ConsentRepository(database: database)
        var participantCount = 0
        var enrollmentCount = 0
        while true {
            try Task.checkCancellation()
            let page = try await Self.captureOwnerPage("capture_owners", on: sql)
            guard !page.isEmpty else { break }
            for owner in page {
                do {
                    if let participant = owner.participantID {
                        let enrollment = try await repository.lockEnrollment(id: owner.id, on: database)
                        guard enrollment.$participant.id == participant, enrollment.$study.id == studyID, enrollment.withdrawnAt == nil else {
                            throw scope.value.subjectIds == nil ? Self.changedCaptureOwners : ExportScope.invalidSubjects
                        }
                        enrollmentCount += 1
                    } else {
                        _ = try await repository.lockParticipant(id: owner.id, on: database)
                        participantCount += 1
                    }
                } catch let error as ServerError where error.status == .notFound {
                    throw scope.value.subjectIds == nil ? Self.changedCaptureOwners : ExportScope.invalidSubjects
                }
            }
        }
        if let subjects = scope.value.subjectIds, enrollmentCount != subjects.count {
            throw ExportScope.invalidSubjects
        }
        return .init(studyID: studyID, scope: scope, sql: sql, participantCount: participantCount)
    }

    /// After locking the study, compare with a fresh READ COMMITTED snapshot. Study foreign
    /// key locking prevents new enrollments from committing while the study is locked,
    /// and terminal withdrawal prevents excluded enrollments from becoming eligible.
    /// The cursors are transaction-local and also close on rollback.
    func verifyCaptureOwners(_ owners: CaptureOwners, studyID: UUID, scope: ExportScope) async throws {
        guard database.inTransaction, let sql = database as? any SQLDatabase else { throw AuditError.transactionRequired }
        guard sql.dialect.name == "postgresql" else {
            return
        }
        let selection = Self.captureOwnerSelection(studyID: studyID, scope: scope)
        try await sql.raw("MOVE ABSOLUTE \(literal: owners.participantCount) IN capture_owners").run()
        try await sql.raw("""
            DECLARE current_capture_owners NO SCROLL CURSOR FOR
            SELECT e.id, e.participant_id FROM enrollments e WHERE \(selection) ORDER BY e.id
            """)
            .run()
        while true {
            try Task.checkCancellation()
            let locked = try await Self.captureOwnerPage("capture_owners", on: sql)
            let current = try await Self.captureOwnerPage("current_capture_owners", on: sql)
            guard locked == current else { throw Self.changedCaptureOwners }
            if locked.isEmpty { break }
        }
        try await sql.raw("CLOSE current_capture_owners").run()
        try await sql.raw("CLOSE capture_owners").run()
    }

    /// The first sealed grant page of every event on a capture page, keyed by event, in grant ID order.
    /// Only an event that fills its first page needs `captureGrantPage` for the rest.
    func captureFirstGrantPages(
        _ outputs: [Output], studyID: UUID, eligible: SQLQueryString
    ) async throws -> [UUID: [StudyDataFence.Grant]] {
        guard database.inTransaction, let sql = database as? any SQLDatabase else { throw AuditError.transactionRequired }
        guard !outputs.isEmpty else {
            return [:]
        }
        let events = Dictionary(outputs.map { ($0.nodeID, $0.eventID) }) { first, _ in first }
        let rows = try await sql.raw("""
            WITH eligible AS (\(eligible))
            SELECT id, node_id, enrollment_id, consent_id, publication_id, revision FROM (
                SELECT g.id, g.node_id, g.enrollment_id, g.consent_id, g.publication_id, g.revision,
                    ROW_NUMBER() OVER (PARTITION BY e.event_id ORDER BY g.id) AS position
                FROM \(Self.liveGrants(studyID: studyID)) AND g.node_id IN (\(binds: Array(events.keys)))
            ) ranked
            WHERE position <= \(literal: StudyExportCaptureStore.grantsPerPage)
            ORDER BY id
            """)
            .all()
        var pages: [UUID: [StudyDataFence.Grant]] = [:]
        for row in rows {
            let grant = try StudyDataFence.Grant(row: row)
            guard let event = events[grant.nodeID] else { throw ServerError.unexpectedError }
            pages[event, default: []].append(grant)
        }
        return pages
    }

    func captureGrantPage(
        nodeIDs: [UUID], studyID: UUID, eligible: SQLQueryString, after: UUID?
    ) async throws -> [StudyDataFence.Grant] {
        guard database.inTransaction, let sql = database as? any SQLDatabase else { throw AuditError.transactionRequired }
        let boundary: SQLQueryString = after.map { "AND g.id > \(bind: $0)" } ?? ""
        return try await grantRows(
            studyID: studyID,
            matching: "g.node_id IN (\(binds: nodeIDs)) \(boundary)",
            eligible: eligible,
            order: "g.id",
            limit: StudyExportCaptureStore.grantsPerPage,
            on: sql
        ).map(StudyDataFence.Grant.init(row:))
    }

    /// The caller holds the frozen owner locks and supplies membership validated against the sealed capture:
    /// consecutive events with inline grants, or one sealed grant page of a single event with the outputs it names.
    /// Visits groups of complete events in capture order. A consumer can write private output,
    /// and may release it only after this transaction has checked every page and committed its audit.
    nonisolated(nonsending) func forEachFrozenPage(
        _ snapshot: ExportMembership,
        scope: ExportScope,
        // swiftlint:disable:next discouraged_optional_collection - An empty verified result is distinct from a pending check.
        verifiedReceiving: Set<UUID>? = nil,
        consume: (StudyDataFence) async throws -> Void
    ) async throws {
        guard database.inTransaction, let sql = database as? any SQLDatabase else { throw AuditError.transactionRequired }
        let studyID = snapshot.header.studyID
        let eligible = try Self.eligibleOutputs(studyID: studyID, versions: .history, on: sql, matching: scope.outputPredicate(on: sql))
        let capturedGrants = Dictionary(grouping: snapshot.grants, by: \.nodeID)
        var verifiedGrants = 0
        var verifiedReceivingCount = 0
        var start = 0
        while start < snapshot.outputs.count {
            try Task.checkCancellation()
            var end = min(start + 64, snapshot.outputs.count)
            while end < snapshot.outputs.count, snapshot.outputs[end - 1].eventID == snapshot.outputs[end].eventID {
                end += 1
            }
            let outputs = Array(snapshot.outputs[start..<end])
            let page = Page(outputs: outputs, nextBefore: nil)
            var grants: [StudyDataFence.Grant] = []
            for offset in stride(from: 0, to: outputs.count, by: 64) {
                let nodes = outputs[offset..<min(offset + 64, outputs.count)]
                let ids = nodes.map(\.nodeID)
                let exact = Set(nodes.flatMap { capturedGrants[$0.nodeID] ?? [] })
                let current = try await frozenOutputs(ids, eligible: eligible, on: sql)
                guard current.count == nodes.count, zip(nodes, current).allSatisfy({ $0.matchesFrozenIdentity($1) }),
                      Set(exact.map(\.nodeID)) == Set(ids) else { throw ServerError.forbidden }
                grants.append(contentsOf: try await frozenGrants(exact, studyID: studyID, eligible: eligible, on: sql))
            }
            let events = Set(outputs.map(\.eventID))
            let captureReceiving = snapshot.receiving.intersection(events)
            let receiving: Set<UUID>
            if let verifiedReceiving {
                receiving = verifiedReceiving
            } else {
                receiving = try await StudyDeviceUnitDisclosure.receivingEvents(events, studyID: studyID, on: database)
            }
            guard captureReceiving.isSubset(of: receiving) else { throw ServerError.forbidden }
            let enrollments = Set(outputs.map(\.enrollmentID)).map {
                StudyDataFence.EnrollmentSnapshot(id: $0, endsAt: snapshot.enrollmentEnds[$0])
            }
            try await consume(.init(page: page, grants: grants, enrollments: enrollments))
            verifiedGrants += grants.count
            verifiedReceivingCount += captureReceiving.count
            start = end
        }
        guard verifiedGrants == snapshot.grants.count, verifiedReceivingCount == snapshot.receiving.count else { throw ServerError.forbidden }
    }

    private func frozenOutputs(_ ids: [UUID], eligible: SQLQueryString, on sql: any SQLDatabase) async throws -> [Output] {
        try await sql.raw("""
            WITH eligible AS (\(eligible)) SELECT * FROM eligible WHERE node_id IN (\(binds: ids))
            ORDER BY received_at DESC, event_id DESC, node_id DESC
            """)
            .all()
            .map(Output.init(row:))
    }

    private func frozenGrants(
        _ captured: Set<ExportMembership.Grant>, studyID: UUID, eligible: SQLQueryString, on sql: any SQLDatabase
    ) async throws -> [StudyDataFence.Grant] {
        // Later grants must not change the captured archive. Only request the exact IDs retained at capture.
        let ids = captured.map(\.id).sorted { $0.uuidString < $1.uuidString }
        var result: [StudyDataFence.Grant] = []
        for offset in stride(from: 0, to: ids.count, by: 128) {
            let batch = Array(ids[offset..<min(offset + 128, ids.count)])
            let grants = try await exactGrants(
                studyID: studyID, matching: "g.id IN (\(binds: batch))", eligible: eligible, on: sql
            )
            guard grants.count == batch.count, grants.allSatisfy({ captured.contains(.init($0)) }) else { throw ServerError.forbidden }
            result.append(contentsOf: grants)
        }
        // Match the stable node/revision/id order of capture independently of grant-ID batch boundaries.
        return result.sorted { lhs, rhs in
            (lhs.nodeID.uuidString, lhs.revision, lhs.id.uuidString) < (rhs.nodeID.uuidString, rhs.revision, rhs.id.uuidString)
        }
    }

    private func lockEnrollments(
        for page: Page, studyID: UUID, tasks: [TaskExportMember], subjectOwners: [UUID: UUID]
    ) async throws -> [StudyDataFence.EnrollmentSnapshot] {
        let repository = ConsentRepository(database: database)
        // Admission, attribution and source lifecycle all lock participant before enrollment.
        let outputsByEnrollment = Dictionary(grouping: page.outputs, by: \.enrollmentID)
        let tasksByEnrollment = Dictionary(grouping: tasks, by: \.enrollment)
        let participantIDs = Set(page.outputs.map(\.participantID) + tasks.map(\.participant) + subjectOwners.values)
        for id in participantIDs.sorted(by: { $0.uuidString < $1.uuidString }) {
            _ = try await repository.lockParticipant(id: id, on: database)
        }
        var enrollments: [StudyDataFence.EnrollmentSnapshot] = []
        let enrollmentIDs = Set(outputsByEnrollment.keys).union(tasksByEnrollment.keys).union(subjectOwners.keys)
        for id in enrollmentIDs.sorted(by: { $0.uuidString < $1.uuidString }) {
            let enrollment: Enrollment
            do {
                enrollment = try await repository.lockEnrollment(id: id, on: database)
            } catch let error as ServerError where error.status == .notFound && subjectOwners[id] != nil {
                throw ExportScope.invalidSubjects
            }
            if let owner = subjectOwners[id],
               enrollment.$study.id != studyID || enrollment.withdrawnAt != nil || enrollment.$participant.id != owner {
                throw ExportScope.invalidSubjects
            }
            guard enrollment.$study.id == studyID, enrollment.withdrawnAt == nil,
                  (tasksByEnrollment[id] ?? []).allSatisfy({ $0.participant == enrollment.$participant.id }),
                  (outputsByEnrollment[id] ?? []).allSatisfy({ $0.participantID == enrollment.$participant.id }) else {
                throw tasksByEnrollment[id] == nil ? Self.changedPage : ServerError.forbidden
            }
            enrollments.append(.init(id: id, endsAt: enrollment.endsAt, stateVersion: enrollment.stateVersion))
        }
        return enrollments
    }

    private func exactGrants(
        studyID: UUID, matching predicate: SQLQueryString, eligible: SQLQueryString, on sql: any SQLDatabase
    ) async throws -> [StudyDataFence.Grant] {
        let rows = try await grantRows(
            studyID: studyID, matching: predicate, eligible: eligible, order: "g.node_id, g.revision, g.id", limit: 8193, on: sql
        )
        guard rows.count <= 8192 else { throw StudyProjectionJSON.Failure.outputTooLarge }
        return try rows.map { try StudyDataFence.Grant(row: $0) }
    }

    // swiftlint:disable:next function_parameter_count
    private func grantRows(
        studyID: UUID,
        matching predicate: SQLQueryString,
        eligible: SQLQueryString,
        order: SQLQueryString,
        limit: Int,
        on sql: any SQLDatabase
    ) async throws -> [any SQLRow] {
        try await sql.raw("""
            WITH eligible AS (\(eligible))
            SELECT g.id, g.node_id, g.enrollment_id, g.consent_id, g.publication_id, g.revision
            FROM \(Self.liveGrants(studyID: studyID)) AND \(predicate)
            ORDER BY \(order) LIMIT \(bind: limit)
            """)
            .all()
    }
}

extension StudyDataQuery.Output {
    /// Currentness can change after capture. The custody and study identities cannot.
    fileprivate func matchesFrozenIdentity(_ live: Self) -> Bool {
        nodeID == live.nodeID && eventID == live.eventID && sourceID == live.sourceID &&
            enrollmentID == live.enrollmentID && participantID == live.participantID && recordID == live.recordID &&
            outputBindingID == live.outputBindingID && fullURL == live.fullURL && receivedAt == live.receivedAt
    }
}
