// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import TroveAPITypes


/// Queue and custody boundary used by the internal task observation worker.
struct TaskObservationDerivationStore: Sendable {
    struct Scope: Equatable, Sendable {
        let participantID: UUID
        let enrollmentID: UUID
        let studyID: UUID
        let groupID: UUID
    }

    struct Evidence: Equatable, Sendable {
        let scope: Scope
        let completionID: UUID
        let version: Int64
        let receipt: Components.Schemas.TaskCompletionReceipt
        let admission: TaskAdmission
        let responseArtifactID: UUID
    }

    struct Work: Sendable {
        let evidence: Evidence
        let receiptJSON: String
        let source: SourceBinding
        let key: SourceIdentityKeyStore.Recovered

        fileprivate init(evidence: Evidence, receiptJSON: String, source: SourceBinding, key: SourceIdentityKeyStore.Recovered) {
            self.evidence = evidence
            self.receiptJSON = receiptJSON
            self.source = source
            self.key = key
        }
    }

    let database: any Database
    let keys: SourceIdentityKeyStore

    /// Called only for an eligible new receipt, inside its accepting transaction.
    /// Task completion already holds the enrollment lock. Source and key creation happen later.
    static func enqueue(completionID: UUID, store: TaskOccurrenceStore) async throws {
        guard store.database.inTransaction, store.enrollment.withdrawnAt == nil else { throw ServerError.forbidden }
        let row = try await store.sql.raw("""
            INSERT INTO task_observation_derivations (completion_id, task_id, enrollment_id)
            SELECT c.id, t.id, t.enrollment_id
            FROM task_completions c JOIN task_occurrences t ON t.id = c.task_id
            JOIN enrollments e ON e.id = t.enrollment_id
            JOIN published_studies p ON p.id = t.publication_id AND p.study_id = e.study_id
            WHERE c.id = \(bind: completionID) AND e.id = \(bind: store.enrollmentID)
                AND e.participant_id = \(bind: store.participantID) AND e.study_id = \(bind: store.enrollment.$study.id)
                AND e.withdrawn_at IS NULL
                AND NOT EXISTS (SELECT 1 FROM task_observation_derivations d WHERE d.completion_id = c.id)
            RETURNING completion_id
            """)
            .first()
        if row == nil {
            let existing = try await store.sql.raw("""
                SELECT 1 FROM task_observation_derivations WHERE completion_id = \(bind: completionID)
                AND enrollment_id = \(bind: store.enrollmentID)
                """)
                .first()
            guard existing != nil else { throw ServerError.forbidden }
        }
    }

    /// Discovery supplies candidates only. A worker may advance past a failed item and retry on the next scan.
    func pending(after: UUID? = nil, limit: Int = 50) async throws -> [UUID] {
        guard (1...100).contains(limit), let sql = database as? any SQLDatabase else { throw ServerError.unexpectedError }
        let boundary: SQLQueryString = after.map { "AND d.completion_id > \(bind: $0)" } ?? ""
        return try await sql.raw("""
            SELECT d.completion_id FROM task_observation_derivations d
            JOIN enrollments e ON e.id = d.enrollment_id
            LEFT JOIN task_observation_sources scope ON scope.enrollment_id = e.id
            LEFT JOIN source_bindings s ON s.id = scope.source_id
            WHERE d.clinical_event_id IS NULL AND e.withdrawn_at IS NULL AND s.revoked_at IS NULL \(boundary)
            ORDER BY d.completion_id LIMIT \(bind: limit)
            """)
            .all()
            .map { try $0.decode(column: "completion_id", as: UUID.self) }
    }

    /// Recover the key in a short transaction. Artifact downloads and validation follow outside it.
    /// Concurrent workers may prepare the same item. Only one can commit it.
    func prepare(completionID: UUID, audit: AuditEvent.Context) async throws -> Work? {
        try await database.transaction { transaction in
            let locked = try await lock(completionID: completionID, on: transaction)
            guard locked.eventID == nil else {
                return nil
            }
            let source = try await bindSource(locked, audit: audit, on: transaction)
            let key = try await keys.recover(sourceID: source.id, participantID: source.participantID, on: transaction)
            return .init(evidence: locked.evidence, receiptJSON: locked.receiptJSON, source: source, key: key)
        }
    }
}


extension TaskObservationDerivationStore {
    private struct Locked {
        let evidence: Evidence
        let issuer: String
        let enrollmentEnd: Date?
        let receiptJSON: String
        let sourceID: UUID?
        let eventID: UUID?
    }

    // The discovered owner IDs are lock hints. Read the binding and its evidence again under the locks.
    private func lock(completionID: UUID, on transaction: any Database) async throws -> Locked {
        let sql = try Self.sql(transaction)
        guard let owner = try await sql.raw("""
            SELECT e.id, e.participant_id, e.study_id FROM task_observation_derivations d
            JOIN enrollments e ON e.id = d.enrollment_id WHERE d.completion_id = \(bind: completionID)
            """)
            .first() else { throw ServerError.forbidden }
        let enrollmentID = try owner.decode(column: "id", as: UUID.self)
        let participantID = try owner.decode(column: "participant_id", as: UUID.self)
        let studyID = try owner.decode(column: "study_id", as: UUID.self)
        let repository = ConsentRepository(database: transaction)
        let participant = try await repository.lockParticipant(id: participantID, on: transaction)
        let enrollment = try await repository.lockEnrollment(id: enrollmentID, on: transaction)
        guard enrollment.$participant.id == participantID, enrollment.$study.id == studyID,
              enrollment.withdrawnAt == nil else { throw ServerError.forbidden }
        let study = try await StudyRepository(database: transaction).lockStudy(id: studyID, on: transaction)
        let scope = Scope(participantID: participantID, enrollmentID: enrollmentID, studyID: studyID, groupID: study.$group.id)
        let row = try await Self.receiptRow(completionID: completionID, scope: scope, on: sql)
        let evidence = try await Self.evidence(row, scope: scope, enrollment: enrollment, on: transaction)
        return try .init(
            evidence: evidence,
            issuer: participant.identityProviderIssuer,
            enrollmentEnd: enrollment.endsAt,
            receiptJSON: row.decode(column: "receipt", as: String.self),
            sourceID: row.decode(column: "source_id", as: UUID?.self),
            eventID: row.decode(column: "clinical_event_id", as: UUID?.self)
        )
    }
}


extension TaskObservationDerivationStore {
    private static func receiptRow(completionID: UUID, scope: Scope, on sql: any SQLDatabase) async throws -> any SQLRow {
        let artifactLock: SQLQueryString = sql.dialect.name == "postgresql" ? "FOR SHARE OF a" : ""
        guard let row = try await sql.raw("""
            SELECT d.completion_id, d.source_id, d.clinical_event_id, c.task_id, c.session_id, c.version,
                c.receipt, s.evidence, c.response_artifact_id, a.digest,
                p.id AS publication_id, p.revision, p.artifact_id AS publication_artifact_id
            FROM task_observation_derivations d
            JOIN task_completions c ON c.id = d.completion_id AND c.task_id = d.task_id
            JOIN task_sessions s ON s.id = c.session_id AND s.task_id = c.task_id
            JOIN task_occurrences t ON t.id = c.task_id AND t.enrollment_id = d.enrollment_id
            JOIN published_studies p ON p.id = t.publication_id AND p.study_id = \(bind: scope.studyID)
            JOIN stored_artifacts a ON a.id = c.response_artifact_id AND a.owner_id = t.enrollment_id
            WHERE d.completion_id = \(bind: completionID) AND d.enrollment_id = \(bind: scope.enrollmentID)
                AND a.study_id = \(bind: scope.studyID) AND a.group_id = \(bind: scope.groupID)
                AND a.purpose = 'taskResponse' AND a.state = 'retained'
                AND a.byte_count BETWEEN 1 AND \(bind: FHIRValidationClient.maximumBytes)
            \(artifactLock)
            """)
            .first() else { throw ServerError.forbidden }
        return row
    }

    private static func evidence(
        _ row: any SQLRow, scope: Scope, enrollment: Enrollment, on database: any Database
    ) async throws -> Evidence {
        let completionID = try row.decode(column: "completion_id", as: UUID.self)
        let receipt = try JSONDecoder().decode(
            Components.Schemas.TaskCompletionReceipt.self, from: Data(row.decode(column: "receipt", as: String.self).utf8)
        )
        let admission = try JSONDecoder().decode(TaskAdmission.self, from: Data(row.decode(column: "evidence", as: String.self).utf8))
        let instrument = admission.instrument
        let subject = try StudyDataIdentifiers(studyID: scope.studyID).subject(enrollmentID: scope.enrollmentID)
        guard UUID(uuidString: receipt.id) == completionID,
              try receipt.taskId == row.decode(column: "task_id", as: String.self),
              try UUID(uuidString: receipt.sessionId) == row.decode(column: "session_id", as: UUID.self),
              UUID(uuidString: receipt.consentId) == admission.consentID, receipt.revision == instrument.revision,
              try instrument.revision == row.decode(column: "revision", as: Int.self),
              instrument.studyID == scope.studyID,
              try instrument.publicationID == row.decode(column: "publication_id", as: UUID.self),
              try instrument.artifactID == row.decode(column: "publication_artifact_id", as: UUID.self),
              receipt.questionnaireSHA256 == instrument.sha256, receipt.language == admission.language,
              receipt.subjectIdentifier == admission.subjectIdentifier, receipt.subjectIdentifier.system == subject.system.rawValue,
              receipt.subjectIdentifier.value == subject.value, receipt.performanceWindow == admission.window,
              admission.startedAt <= receipt.acceptedAt,
              try receipt.responseSHA256 == row.decode(column: "digest", as: String.self) else { throw ServerError.forbidden }
        let timeline = try await ConsentCollectionTimeline.load(enrollment: enrollment, on: database, asOf: Date())
        guard timeline.contains(where: { window in
            window.acceptance.consentID == admission.consentID && window.acceptance.publicationID == instrument.publicationID
                && window.acceptance.revision == instrument.revision
                && TaskWindow(opensAt: window.acceptance.acceptedAt, cutoffAt: window.end).admits(admission.startedAt)
        }) else { throw ServerError.forbidden }
        return try .init(
            scope: scope,
            completionID: completionID,
            version: row.decode(column: "version", as: Int64.self),
            receipt: receipt,
            admission: admission,
            responseArtifactID: row.decode(column: "response_artifact_id", as: UUID.self)
        )
    }
}


extension TaskObservationDerivationStore {
    private func bindSource(_ locked: Locked, audit: AuditEvent.Context, on transaction: any Database) async throws -> SourceBinding {
        let evidence = locked.evidence
        let scope = evidence.scope
        let sql = try Self.sql(transaction)
        if let sourceID = locked.sourceID {
            return try await Self.activeSource(id: sourceID, scope: scope, on: sql)
        }
        let stored = try await sql.raw("""
            SELECT source_id FROM task_observation_sources WHERE enrollment_id = \(bind: scope.enrollmentID)
            """)
            .first()
        let source = if let stored {
            try await Self.activeSource(id: stored.decode(column: "source_id", as: UUID.self), scope: scope, on: sql)
        } else {
            try await createSource(locked, audit: audit, on: transaction)
        }
        let updated = try await sql.raw("""
            UPDATE task_observation_derivations SET source_id = \(bind: source.id)
            WHERE completion_id = \(bind: evidence.completionID) AND source_id IS NULL AND clinical_event_id IS NULL
            RETURNING completion_id
            """)
            .first()
        guard updated != nil else { throw ServerError.unexpectedError }
        return source
    }

    private func createSource(_ locked: Locked, audit: AuditEvent.Context, on transaction: any Database) async throws -> SourceBinding {
        let sql = try Self.sql(transaction)
        let scope = locked.evidence.scope
        let subject = try StudyDataIdentifiers(studyID: scope.studyID).subject(enrollmentID: scope.enrollmentID)
        let id = UUID()
        let keyID = UUID()
        let root = locked.issuer + "/trove/sources/" + id.uuidString.lowercased()
        let namespaces = try SourceIdentityNamespaces.assign(root: root, keyID: keyID)
        guard let row = try await sql.raw("""
            INSERT INTO source_bindings (
                id, participant_id, key_id, key_epoch, repository_kind, kind,
                identifier_root, event_identifier_system, participant_identifier_system, participant_identifier_value, created_at
            ) VALUES (
                \(bind: id), \(bind: scope.participantID), \(bind: keyID), '1',
                \(bind: SourceRepositoryKind.questionnaireResponse.rawValue), \(bind: SourceKind.taskResponseWorker.rawValue),
                \(bind: root), \(bind: namespaces.recordVersion.rawValue), \(bind: subject.system.rawValue), \(bind: subject.value), \(bind: Date())
            ) RETURNING *
            """)
            .first() else { throw ServerError.unexpectedError }
        let source = try SourceBinding(row: row)
        try await sql.raw("""
            INSERT INTO task_observation_sources (enrollment_id, study_id, participant_id, source_id)
            VALUES (\(bind: scope.enrollmentID), \(bind: scope.studyID), \(bind: scope.participantID), \(bind: source.id))
            """)
            .run()
        _ = try await keys.provision(context: source.keyContext, on: transaction)
        try await AuditRepository.recordMutation(.init(
            context: audit,
            action: .sourceRegistered,
            scope: .participantSource(participantID: scope.participantID, sourceBindingID: source.id),
            target: .init(id: source.id)
        ), on: transaction)
        return source
    }
}


extension TaskObservationDerivationStore {
    private static func activeSource(id: UUID, scope: Scope, on sql: any SQLDatabase) async throws -> SourceBinding {
        guard let row = try await sql.raw("""
            UPDATE source_bindings SET revoked_at = revoked_at
            WHERE id = \(bind: id) AND participant_id = \(bind: scope.participantID) AND revoked_at IS NULL
                AND EXISTS (
                    SELECT 1 FROM task_observation_sources s WHERE s.source_id = source_bindings.id
                        AND s.enrollment_id = \(bind: scope.enrollmentID) AND s.study_id = \(bind: scope.studyID)
                        AND s.participant_id = source_bindings.participant_id
                )
            RETURNING *
            """)
            .first() else { throw ServerError.forbidden }
        let source = try SourceBinding(row: row)
        let subject = try StudyDataIdentifiers(studyID: scope.studyID).subject(enrollmentID: scope.enrollmentID)
        guard source.kind == .taskResponseWorker, source.repositoryKind == .questionnaireResponse,
              source.participantIdentifierSystem == subject.system.rawValue, source.participantIdentifierValue == subject.value else {
            throw ServerError.forbidden
        }
        return source
    }

    private static func sql(_ database: any Database) throws -> any SQLDatabase {
        guard database.inTransaction else { throw AuditError.transactionRequired }
        guard let sql = database as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
        return sql
    }
}


extension TaskObservationDerivationStore {
    struct WorkerWrite: Sendable {
        let projection: TaskObservationGrantProjection
        let intent: ClinicalEventIntent
        let eventID: UUID
        let audit: AuditEvent.Context

        fileprivate init(projection: TaskObservationGrantProjection, intent: ClinicalEventIntent, audit: AuditEvent.Context) {
            self.projection = projection
            self.intent = intent
            self.audit = audit
            eventID = UUID()
        }
    }

    /// Issues a fresh plan for a pending receipt. Keep the issued plan for retry without reopening this preflight.
    func prepareWrite(_ prepared: TaskObservationPreparation.Prepared, audit: AuditEvent.Context) async throws -> WorkerWrite {
        guard !database.inTransaction else { throw ServerError.unexpectedError }
        let projection = try TaskObservationGrantProjection(prepared)
        return try await database.transaction { transaction in
            let sql = try Self.sql(transaction)
            let locked = try await lock(completionID: prepared.receipt.completionID, on: transaction)
            let evidence = locked.evidence
            let scope = evidence.scope
            guard evidence == prepared.receipt, locked.eventID == nil, let sourceID = locked.sourceID,
                  locked.receiptJSON.utf8.elementsEqual(prepared.receiptJSON.utf8) else { throw ServerError.forbidden }
            let lifecycle = try await StudyLifecycle.current(studyID: scope.studyID, on: transaction, requireStored: true)
            try TaskObservationGrantProjection.requireAcceptance(
                at: evidence.receipt.acceptedAt,
                sessionStart: evidence.admission.startedAt,
                lifecycle: lifecycle,
                enrollmentEnd: locked.enrollmentEnd
            )
            let source = try await Self.activeSource(id: sourceID, scope: scope, on: sql)
            let liveKey = try source.keyContext
            let preparedKey = prepared.keyContext
            guard liveKey.sourceID == preparedKey.sourceID, liveKey.participantID == preparedKey.participantID,
                  liveKey.keyID == preparedKey.keyID, liveKey.epoch == preparedKey.epoch,
                  liveKey.identifierRoot.utf8.elementsEqual(preparedKey.identifierRoot.utf8),
                  liveKey.repository == preparedKey.repository else { throw ServerError.forbidden }

            let intent = try ClinicalEventIntent(targets: [
                .init(consentID: evidence.admission.consentID, outputFullURLs: Array(projection.outputURLs))
            ])
            return WorkerWrite(projection: projection, intent: intent, audit: audit)
        }
    }
}
