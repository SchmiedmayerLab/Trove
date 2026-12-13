// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import OpenAPIRuntime
import SQLKit
import TroveAPIServer


extension ConsentService {
    enum TaskAccess: Sendable {
        case session
        case outcome
        case disclosure
    }

    struct TaskOwner: Sendable {
        let task: String
        let enrollment: UUID
        let participant: UUID
        let scope: StudyArtifactScope
        let audit: AuditEvent.Context
    }

    private static func responseBytes(_ body: HTTPBody) async throws -> Data {
        do {
            return try await BoundedRequestBody.collect(body, upTo: FHIRValidationClient.maximumBytes)
        } catch BoundedRequestBody.ReadError.tooLarge {
            throw TaskResultEvidence.tooLarge
        } catch BoundedRequestBody.ReadError.lengthMismatch {
            throw ServerError.badRequest("The task response length does not match the request")
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            throw ServerError(status: .serviceUnavailable, title: "Upload Interrupted", detail: "Retry the unchanged request")
        }
    }

    func owner(of task: String) async throws -> TaskOwner {
        let participant = try await authorizationService.currentParticipantId()
        guard task.utf8.count == 64, let sql = repository.database as? any SQLDatabase,
            let row = try await sql.raw(
                """
                SELECT e.id FROM task_occurrences t JOIN enrollments e ON e.id = t.enrollment_id
                WHERE t.id = \(bind: task) AND e.participant_id = \(bind: participant)
                """
            )
                .first()
        else { throw ServerError.notFound("Task not found") }
        let id = try row.decode(column: "id", as: UUID.self)
        let owned = try await authorizationService.checkParticipantHasEnrollmentAccess(id: id)
        let context = try await verifiedStudyContext(enrollment: owned)
        return .init(task: task, enrollment: id, participant: participant, scope: context.scope, audit: context.audit)
    }

    func withTask<Result: Sendable>(
        _ owner: TaskOwner,
        access: TaskAccess = .session,
        perform: @escaping @Sendable (TaskOccurrenceStore) async throws -> Result
    ) async throws -> Result {
        guard !repository.database.inTransaction else { throw AuditError.disclosureInsideTransaction }
        return try await TaskClock.transaction(on: repository.database) { transaction in
            let enrollment = if access == .disclosure {
                try await self.repository.enrollmentForDisclosure(id: owner.enrollment, on: transaction)
            } else {
                try await self.repository.lockEnrollment(id: owner.enrollment, on: transaction)
            }
            guard enrollment.$participant.id == owner.participant, enrollment.$study.id == owner.scope.studyID else {
                throw ServerError.notFound("Task not found")
            }
            guard enrollment.withdrawnAt == nil, enrollment.endsAt.map({ TaskClock.now() < $0 }) ?? true else {
                throw ServerError.conflict("The enrollment is closed")
            }
            if access == .disclosure || enrollment.taskClosureBase != nil {
                // Study closure can seal the task stream while accepted receipts remain accessible.
                guard access != .session else { throw ServerError.conflict("The enrollment is closed") }
                let lifecycle = try await StudyLifecycle.current(studyID: owner.scope.studyID, on: transaction, requireStored: true)
                guard enrollment.taskClosureBase == nil || !lifecycle.collectsData else {
                    throw ServerError.conflict("The enrollment is closed")
                }
            }
            return try await perform(
                TaskOccurrenceStore(
                    on: transaction,
                    enrollment: enrollment,
                    context: owner.audit,
                    scope: .study(studyID: owner.scope.studyID, groupID: owner.scope.groupID),
                    horizonDays: self.taskAssignment.horizonDays
                )
            )
        }
    }

    /// Confirms the session the device started, possibly offline. The first confirmed session of an occurrence wins.
    func startTaskSession(
        task: String, tag: String, session: UUID, language: LanguageTag, startedAt: Date
    ) async throws -> Components.Schemas.TaskSession {
        let owner = try await owner(of: task)
        let startedAt = try TaskOccurrenceStore.microseconds(startedAt)
        return try await withTask(owner) { store in
            try await StudyLifecycle.current(studyID: owner.scope.studyID, on: store.database, requireStored: true).requireTaskWork()
            let confirmed = try await TaskReceiptTransaction.session(for: task, store: store)
            let evidence: TaskAdmission
            if let confirmed {
                guard confirmed.id == session else { throw ServerError.taskSessionSuperseded }
                evidence = confirmed.evidence
            } else {
                evidence = try await TaskAdmission.firstConfirmation(
                    task: task, store: store, language: language, startedAt: startedAt, now: TaskClock.now()
                )
            }
            guard tag == "\"\(evidence.assignmentVersion)\"" else { throw ServerError.preconditionFailed("The assignment version changed") }
            guard evidence.language == language, evidence.startedAt == startedAt else {
                throw ServerError.conflict("The session language or start changed")
            }
            if confirmed == nil {
                try await TaskReceiptTransaction.confirm(session: session, task: task, evidence: evidence, store: store)
            }
            try await TaskReceiptTransaction.disclose(session, store: store, action: .taskSessionDisclosure)
            return .init(
                id: session.uuidString.lowercased(),
                taskId: task,
                consentId: evidence.consentID.uuidString.lowercased(),
                language: evidence.language,
                startedAt: evidence.startedAt,
                performanceWindow: evidence.window,
                subjectIdentifier: evidence.subjectIdentifier
            )
        }
    }

    func completeTask(
        task: String,
        session: UUID,
        command: UUID,
        body: HTTPBody,
        publications: PublishedStudyService
    ) async throws -> Components.Schemas.TaskCompletionReceipt {
        let owner = try await owner(of: task)
        let response = try await Self.responseBytes(body)
        let digest = FHIRValidationClient.digest(response)
        let command = TaskReceiptTransaction(task: task, sessionID: session, commandID: command, digest: digest)
        let initial = try await withTask(owner, access: .outcome) { try await command.prepare(store: $0, response: response) }
        switch initial {
        case .replay(let receipt):
            return receipt
        case let .pending(evidence, authored):
            let check = try await publications.checkTaskResponse(
                instrument: evidence.instrument,
                sessionLanguage: evidence.language,
                subject: evidence.subjectIdentifier,
                response: response
            )
            let validation = check.validation
            guard validation.status == .valid, validation.questionnaireSHA256 == evidence.instrument.sha256,
                  validation.responseSHA256 == digest else {
                throw ServerError(
                    status: .unprocessableContent,
                    title: "Invalid task response",
                    detail: "The response did not pass the task checks"
                )
            }
            let artifacts = ArtifactStore(database: repository.database, storage: storageService)
            let artifact = try await artifacts.stage(
                response, purpose: .taskResponse, ownerID: owner.enrollment, scope: owner.scope, now: TaskClock.now()
            )
            return try await withTask(owner, access: .outcome) { store in
                switch try await command.prepare(store: store, response: response, checkedAuthored: authored) {
                case .replay(let receipt): return receipt
                case let .pending(current, _):
                    guard current == evidence, artifact.digest == digest else {
                        throw ServerError.conflict("The task changed during validation")
                    }
                    return try await command.commit(
                        admission: (current, authored),
                        artifact: artifact,
                        artifacts: artifacts,
                        store: store,
                        queuesObservationDerivation: check.queuesObservationDerivation
                    )
                }
            }
        }
    }
}
