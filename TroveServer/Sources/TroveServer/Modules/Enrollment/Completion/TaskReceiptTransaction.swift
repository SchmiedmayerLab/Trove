// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import SQLKit
import TroveAPIServer


struct TaskReceiptTransaction: Sendable {
    typealias Receipt = Components.Schemas.TaskCompletionReceipt

    enum Preparation: Sendable {
        case replay(Receipt)
        case pending(TaskAdmission, authored: String)
    }

    let task: String
    let sessionID: UUID
    let commandID: UUID
    let digest: String

    static func nextVersion(after version: Int64) throws -> Int64 {
        guard (0..<(Int64.max / 2)).contains(version) else { throw ServerError.unexpectedError }
        return version + 1
    }

    /// Called under the enrollment lock. Reading the watermark can outlast the enrollment.
    static func admitOutcome(store: TaskOccurrenceStore) async throws -> (version: Int64, admittedAt: Date) {
        let version = try await nextVersion(after: store.watermark())
        let now = TaskClock.now()
        try requireUnexpiredEnrollment(store, at: now)
        return (version, now)
    }

    /// The enrollment and lifecycle locks also protect the time checks for device-recorded outcomes.
    static func admitOutcome(
        store: TaskOccurrenceStore, evidence: TaskAdmission, recorded: String, ceilingRefusal: ServerError
    ) async throws -> (version: Int64, admittedAt: Date) {
        let admission = try await admitOutcome(store: store)
        try TaskResultEvidence.requireWithinCeiling(recorded, at: admission.admittedAt, refusal: ceilingRefusal)
        try evidence.requireRecordedStart(at: admission.admittedAt)
        try TaskResultEvidence.requireReached(recorded, at: admission.admittedAt)
        return admission
    }

    static func requireUnexpiredEnrollment(_ store: TaskOccurrenceStore, at now: Date) throws {
        guard store.enrollment.endsAt.map({ now < $0 }) ?? true else { throw ServerError.conflict("The enrollment is closed") }
    }

    static func session(for task: String, store: TaskOccurrenceStore) async throws -> (id: UUID, evidence: TaskAdmission)? {
        guard let row = try await store.sql.raw("SELECT id, evidence FROM task_sessions WHERE task_id = \(bind: task)").first() else {
            return nil
        }
        let json = try row.decode(column: "evidence", as: String.self)
        return try (row.decode(column: "id", as: UUID.self), JSONDecoder().decode(TaskAdmission.self, from: Data(json.utf8)))
    }

    /// Records the device's session as the occurrence's one session. The device chooses the ID; one that names another
    /// occurrence's session is refused.
    static func confirm(session: UUID, task: String, evidence: TaskAdmission, store: TaskOccurrenceStore) async throws {
        let json = String(decoding: try JSONEncoder().encode(evidence), as: UTF8.self)
        // Evidence lookup can outlast the enrollment even while its lock is held.
        try requireUnexpiredEnrollment(store, at: TaskClock.now())
        let inserted = try await store.sql.raw(
            """
            INSERT INTO task_sessions (id, task_id, evidence) VALUES (\(bind: session), \(bind: task), \(bind: json))
            ON CONFLICT (id) DO NOTHING RETURNING id
            """
        )
            .first()
        guard inserted != nil else { throw ServerError.conflict("The session ID is already in use") }
        try await AuditRepository.recordMutation(
            .init(context: store.audit, action: .taskSessionStarted, scope: store.scope, target: .init(id: session)),
            on: store.database
        )
    }

    static func disclose(_ id: UUID, store: TaskOccurrenceStore, action: AuditEvent.Action = .taskReceiptDisclosure) async throws {
        try await AuditRepository.recordDisclosureIntent(
            .init(context: store.audit, action: action, scope: store.scope, target: .init(id: id)),
            on: store.database
        )
    }

    static func requireSession(task: String, id: UUID, store: TaskOccurrenceStore) async throws -> (id: UUID, evidence: TaskAdmission) {
        guard let confirmed = try await session(for: task, store: store) else {
            throw ServerError.preconditionFailed("The session of the task was not confirmed")
        }
        guard confirmed.id == id else { throw ServerError.taskSessionSuperseded }
        return confirmed
    }

    static func storedCompletion(
        task: String, session: (id: UUID, evidence: TaskAdmission), command: UUID, store: TaskOccurrenceStore
    ) async throws -> Receipt? {
        guard let row = try await store.sql.raw(
            """
            SELECT c.id, c.task_id, c.command_id, c.receipt, a.digest
            FROM task_completions c LEFT JOIN stored_artifacts a ON a.id = c.response_artifact_id
            WHERE c.session_id = \(bind: session.id)
            """
        )
            .first() else { return nil }
        let json = try row.decode(column: "receipt", as: String.self)
        let receipt = try JSONDecoder().decode(Receipt.self, from: Data(json.utf8))
        let receiptID = try row.decode(column: "id", as: UUID.self)
        let evidence = session.evidence
        guard try row.decode(column: "task_id", as: String.self) == task,
              UUID(uuidString: receipt.id) == receiptID, receipt.taskId == task, UUID(uuidString: receipt.sessionId) == session.id,
              UUID(uuidString: receipt.consentId) == evidence.consentID, receipt.revision == evidence.instrument.revision,
              receipt.questionnaireSHA256 == evidence.instrument.sha256, receipt.language == evidence.language,
              receipt.subjectIdentifier == evidence.subjectIdentifier, receipt.performanceWindow == evidence.window,
              try row.decode(column: "digest", as: String?.self) == receipt.responseSHA256 else {
            throw ServerError.internalServerError("Stored task receipt does not match its session or response")
        }
        guard try row.decode(column: "command_id", as: UUID.self) == command else {
            throw ServerError.conflict("The task already has a different completion")
        }
        return receipt
    }

    func prepare(store: TaskOccurrenceStore, response: Data, checkedAuthored: String? = nil) async throws -> Preparation {
        let session = try await Self.requireSession(task: task, id: sessionID, store: store)
        if let receipt = try await Self.storedCompletion(task: task, session: session, command: commandID, store: store) {
            guard receipt.responseSHA256 == digest else {
                throw ServerError.conflict("The task already has a different completion")
            }
            try await Self.disclose(receipt.id.requireId(), store: store)
            try Self.requireUnexpiredEnrollment(store, at: TaskClock.now())
            return .replay(receipt)
        }
        let now = TaskClock.now()
        let evidence = session.evidence
        let output: Result<String, any Error>
        if let checkedAuthored {
            try TaskResultEvidence.requireWithinCeiling(checkedAuthored, at: now, refusal: TaskResultEvidence.invalidOutput)
            output = .success(checkedAuthored)
        } else {
            // A whole-second authored time may share the second of the session start.
            output = try TaskResultEvidence.preflight(
                response,
                opens: max(evidence.window.start, evidence.startedAt.flooredToSecond),
                cutoff: evidence.window.end,
                subject: (evidence.subjectIdentifier.system, evidence.subjectIdentifier.value),
                now: now
            )
        }
        let pauses = try await evidence.checkPendingOutcome(task: task, store: store, now: now)
        let authored = try output.get()
        try TaskResultEvidence.requireReached(authored, at: now)
        try TaskResultEvidence.requireOutsidePauses(
            authored, pauses: pauses, refusal: ServerError.conflict("The task response was authored while the study was paused")
        )
        return .pending(evidence, authored: authored)
    }

    func commit(
        admission: (evidence: TaskAdmission, authored: String),
        artifact: ArtifactReference,
        artifacts: ArtifactStore,
        store: TaskOccurrenceStore,
        queuesObservationDerivation: Bool
    ) async throws -> Receipt {
        let (evidence, authored) = admission
        let id = UUID()
        // The response was authored within the window; its upload may arrive after the cutoff while the enrollment is open.
        let (version, now) = try await Self.admitOutcome(
            store: store, evidence: evidence, recorded: authored, ceilingRefusal: TaskResultEvidence.invalidOutput
        )
        let receipt = Receipt(
            id: id.uuidString.lowercased(),
            taskId: task,
            sessionId: sessionID.uuidString.lowercased(),
            consentId: evidence.consentID.uuidString.lowercased(),
            revision: evidence.instrument.revision,
            questionnaireSHA256: evidence.instrument.sha256,
            responseSHA256: digest,
            language: evidence.language,
            authored: authored,
            acceptedAt: now,
            performanceWindow: evidence.window,
            subjectIdentifier: evidence.subjectIdentifier
        )
        let json = String(decoding: try JSONEncoder().encode(receipt), as: UTF8.self)
        try await artifacts.retain(artifact, on: store.database, now: now)
        try await store.sql.raw(
            """
            INSERT INTO task_completions (id, task_id, session_id, command_id, response_artifact_id, version, receipt)
            VALUES (\(bind: id), \(bind: task), \(bind: sessionID), \(bind: commandID), \(bind: artifact.id), \(bind: version), \(bind: json))
            """
        )
            .run()
        if queuesObservationDerivation {
            try await TaskObservationDerivationStore.enqueue(completionID: id, store: store)
        }
        try await AuditRepository.recordMutation(
            .init(context: store.audit, action: .taskCompletionAccepted, scope: store.scope, target: .init(id: id, version: "\(version)/\(task)")),
            on: store.database
        )
        try await Self.disclose(id, store: store)
        return receipt
    }
}
