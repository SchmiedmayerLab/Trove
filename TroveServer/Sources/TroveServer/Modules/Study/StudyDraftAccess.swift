//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation


extension StudyService {
    /// The committed disclosure intent and captured result share the revocation fence.
    /// Callers must load their complete result on the supplied transaction, not another pool lease.
    /// Reading draft content to run work on it, such as validation, uses the execution stage; the
    /// result of that work is released only after a separate disclosure recheck.
    /// Pass the captured revision when disclosing a result computed from an earlier read.
    func readDraft<Value: Sendable>(
        id: UUID,
        operation: DraftPermission = .inspect,
        stage: DelegationAuthority.Stage = .disclosure,
        disclosingRevision: UUID? = nil,
        read: @escaping @Sendable (Study, any Database) async throws -> Value
    ) async throws -> Value {
        let access = try await authorizationService.delegation.prepare(stage, operation: operation)
        return try await repository.database.transaction { transaction in
            try await TeamRows.useReadCommitted(on: transaction)
            let study = try await self.repository.lockStudy(id: id, on: transaction)
            let context = try await self.authorizationService.delegation.recheck(access, stage: stage, study: study, on: transaction)
            let value = try await read(study, transaction)
            try await AuditRepository.recordDisclosureIntent(AuditEvent(
                context: context,
                action: .studyDraftDisclosure,
                scope: .study(studyID: id, groupID: study.$group.id),
                target: .init(id: id, version: (disclosingRevision ?? study.draftRevision).uuidString)
            ), on: transaction)
            return value
        }
    }

    /// All interpretation-relevant writes advance the same revision, including component and
    /// schedule changes. Authorization, the write and its audit event commit or roll back together.
    func editDraft<Value: Sendable>(
        id: UUID,
        expectedRevision: UUID,
        candidate: ReviewedAuthoringUpdate? = nil,
        edit: @escaping @Sendable (Study, any Database) async throws -> Value
    ) async throws -> Value {
        try await editDraftWithRevision(id: id, expectedRevision: expectedRevision, candidate: candidate, edit: edit).value
    }

    func editDraftWithRevision<Value: Sendable>(
        id: UUID,
        expectedRevision: UUID,
        candidate: ReviewedAuthoringUpdate? = nil,
        edit: @escaping @Sendable (Study, any Database) async throws -> Value
    ) async throws -> (value: Value, revision: UUID) {
        let access = try await authorizationService.delegation.prepare(.apply, operation: .edit, requireLiveAuthority: candidate != nil)
        return try await repository.database.transaction { transaction in
            try await TeamRows.useReadCommitted(on: transaction)
            let study = try await self.repository.lockStudy(id: id, on: transaction)
            let context = try await self.authorizationService.delegation.recheck(access, stage: .apply, study: study, on: transaction)
            try study.requireDraftRevision(expectedRevision)
            guard try await StudyLifecycle.current(studyID: id, on: transaction).archivedAt == nil else {
                throw ServerError.conflict("The study is archived")
            }
            let review = try await candidate?.requireJob(
                study: study, context: context, validatorIdentity: self.authoringValidator.expectedIdentity, on: transaction
            )
            let value = try await edit(study, transaction)
            try await self.repository.advanceDraftRevision(study, on: transaction)
            if let job = review?.record {
                job.appliedRevision = study.draftRevision
                try await job.update(on: transaction)
                try await AuditRepository.recordMutation(AuditEvent(
                    context: context,
                    action: .authoringJobApplied,
                    scope: .study(studyID: id, groupID: study.$group.id),
                    target: .init(id: job.requireId(), version: study.draftRevision.uuidString)
                ), on: transaction)
            }
            try await AuditRepository.recordMutation(AuditEvent(
                context: context,
                action: .studyDraftEdited,
                scope: .study(studyID: id, groupID: study.$group.id),
                target: .init(id: id, version: study.draftRevision.uuidString)
            ), on: transaction)
            if let review {
                try ReviewedAuthoringUpdate.requireFresh(until: review.deadline)
            }
            return (value, study.draftRevision)
        }
    }
}
