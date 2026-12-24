// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import SQLKit
import TroveAPITypes


/// The committed task origin of a retained clinical event. Only the scoped custody read issues this proof.
struct FrozenTaskObservationLineage: Sendable {
    struct Membership: Codable, Equatable, Sendable {
        let occurrence: String
        let completion: UUID
        let version: Int64
        let enrollment: UUID
        let participant: UUID
        let study: UUID
        let publication: UUID
        let revision: Int
        let consent: UUID
        let evidenceHashes: [String]

        init?(task: TaskExportMember) {
            guard let result = task.completion else {
                return nil
            }
            self.init(
                occurrence: task.occurrence,
                completion: result.id,
                version: result.version,
                enrollment: task.enrollment,
                participant: task.participant,
                instrument: task.instrument,
                consent: result.consent,
                evidenceHashes: result.evidenceHashes
            )
        }

        fileprivate init(
            occurrence: String,
            completion: UUID,
            version: Int64,
            enrollment: UUID,
            participant: UUID,
            instrument: PublishedStudyService.TaskInstrument,
            consent: UUID,
            evidenceHashes: [String]
        ) {
            self.occurrence = occurrence
            self.completion = completion
            self.version = version
            self.enrollment = enrollment
            self.participant = participant
            study = instrument.studyID
            publication = instrument.publicationID
            revision = instrument.revision
            self.consent = consent
            self.evidenceHashes = evidenceHashes
        }

        /// Absence is a permitted scope choice. Conflicting captured evidence is an integrity failure.
        func reference(to captured: Self?) throws -> String? {
            guard let captured else {
                return nil
            }
            guard captured == self, version > 0 else { throw ServerError.forbidden }
            return StudyTaskProjection.responseReference(id: completion, version: version)
        }
    }

    let membership: Membership
    let eventID: UUID
    let sourceID: UUID
    let digest: String
    let validator: String
    let authored: String
    private(set) var responseReference: String?

    private init(row: any SQLRow) throws {
        let receiptText = try row.decode(column: "receipt", as: String.self)
        let sessionText = try row.decode(column: "session_evidence", as: String.self)
        let receipt = try JSONDecoder().decode(Components.Schemas.TaskCompletionReceipt.self, from: Data(receiptText.utf8))
        let session = try JSONDecoder().decode(TaskAdmission.self, from: Data(sessionText.utf8))
        let version = try row.decode(column: "version", as: Int64.self)
        let occurrence = try row.decode(column: "task_id", as: String.self)
        let completion = try row.decode(column: "completion_id", as: UUID.self)
        let enrollment = try row.decode(column: "enrollment_id", as: UUID.self)
        let participant = try row.decode(column: "participant_id", as: UUID.self)
        let subject = TaskExportMember.subject(study: session.instrument.studyID, enrollment: enrollment)
        guard version > 0, receipt.taskId == occurrence, UUID(uuidString: receipt.id) == completion,
              try UUID(uuidString: receipt.sessionId) == row.decode(column: "session_id", as: UUID.self),
              UUID(uuidString: receipt.consentId) == session.consentID, receipt.revision == session.instrument.revision,
              receipt.questionnaireSHA256 == session.instrument.sha256, receipt.language == session.language,
              receipt.subjectIdentifier == session.subjectIdentifier, receipt.subjectIdentifier.system == subject.system,
              receipt.subjectIdentifier.value == subject.value,
              try session.instrument.studyID == row.decode(column: "study_id", as: UUID.self),
              try session.instrument.publicationID == row.decode(column: "publication_id", as: UUID.self) else { throw ServerError.forbidden }
        membership = Membership(
            occurrence: occurrence,
            completion: completion,
            version: version,
            enrollment: enrollment,
            participant: participant,
            instrument: session.instrument,
            consent: session.consentID,
            evidenceHashes: [receiptText, sessionText].map { FHIRValidationClient.digest(Data($0.utf8)) }
        )
        eventID = try row.decode(column: "id", as: UUID.self)
        sourceID = try row.decode(column: "source_id", as: UUID.self)
        digest = try row.decode(column: "raw_sha256", as: String.self)
        validator = try row.decode(column: "validator_identity", as: String.self)
        authored = receipt.authored
    }

    func requireScope(outputs: [StudyDataQuery.Output], grants: [StudyDataFence.Grant], study: UUID) throws {
        guard study == membership.study, outputs.allSatisfy({
            $0.eventID == eventID && $0.sourceID == sourceID && $0.enrollmentID == membership.enrollment
                && $0.participantID == membership.participant
        }), grants.allSatisfy({
            $0.enrollmentID == membership.enrollment && $0.consentID == membership.consent
                && $0.publicationID == membership.publication && $0.revision == membership.revision
        }) else { throw ServerError.forbidden }
    }

    func authorizingResponse(_ captured: Membership?) throws -> Self {
        var origin = self
        origin.responseReference = try membership.reference(to: captured)
        return origin
    }
}


extension FrozenTaskObservationLineage {
    static func link(_ responseReference: String?, in resource: inout [String: StudyProjectionJSON]) throws {
        guard let responseReference else {
            return
        }
        guard resource["resourceType"]?.string == "Observation", resource["derivedFrom"] == nil else {
            throw FHIRValidationClient.invalid
        }
        resource["derivedFrom"] = try .array([.object(["type": .string("QuestionnaireResponse"), "reference": .string(responseReference)])])
    }

    /// Read one event and its exact receipt binding, before decoding the retained bytes.
    static func retained(eventID: UUID, on sql: any SQLDatabase) async throws -> (row: any SQLRow, lineage: Self?) {
        guard let row = try await sql.raw("""
            SELECT h.id, h.source_id, h.raw_bytes, h.raw_sha256, h.validator_identity,
                s.kind, s.repository_kind, d.completion_id, d.task_id, d.enrollment_id, scope.study_id, scope.participant_id,
                c.version, c.receipt, c.session_id, ts.evidence AS session_evidence, t.publication_id
            FROM clinical_events h JOIN source_bindings s ON s.id = h.source_id
            LEFT JOIN task_observation_derivations d ON d.clinical_event_id = h.id
            LEFT JOIN task_observation_sources scope ON scope.source_id = d.source_id AND scope.enrollment_id = d.enrollment_id
                AND scope.source_id = h.source_id AND scope.participant_id = s.participant_id
            LEFT JOIN task_completions c ON c.id = d.completion_id AND c.task_id = d.task_id
            LEFT JOIN task_sessions ts ON ts.id = c.session_id AND ts.task_id = c.task_id
            LEFT JOIN task_occurrences t ON t.id = d.task_id AND t.enrollment_id = scope.enrollment_id
            WHERE h.id = \(bind: eventID)
            """)
            .first() else { throw ServerError.forbidden }
        let task = try row.decode(column: "kind", as: String.self) == SourceKind.taskResponseWorker.rawValue
        let repository = try row.decode(column: "repository_kind", as: String.self) == SourceRepositoryKind.questionnaireResponse.rawValue
        let bound = try row.decode(column: "completion_id", as: UUID?.self) != nil
        guard task == repository, task == bound else { throw ServerError.forbidden }
        do {
            return (row, try task ? Self(row: row) : nil)
        } catch {
            throw ServerError.forbidden
        }
    }
}
