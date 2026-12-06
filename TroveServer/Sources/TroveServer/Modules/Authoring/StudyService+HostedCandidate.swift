// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation


extension StudyService {
    struct HostedCandidateAccess: Sendable {
        let context: HostedCandidateContext
        let draft: DraftAccess
    }

    static func requireHostedTarget(_ hosted: HostedCandidateContext?, studyID: UUID, jobID: UUID, componentID: UUID) throws {
        guard let target = hosted?.claim.binding.target else {
            return
        }
        guard target.studyID == studyID, target.jobID == jobID, target.componentID == componentID else {
            throw ServerError.conflict("Hosted candidate target changed")
        }
    }

    static func lockHostedCandidateJob(_ hosted: HostedCandidateContext?, owner: String, on transaction: any Database) async throws {
        guard let binding = hosted?.claim.binding else {
            return
        }
        guard binding.ownerKey == owner else { throw ServerError.forbidden }
        try await lockHostedAuthoringJob(binding.target, owner: owner, on: transaction)
    }

    private static func requireHostedInputs(
        _ binding: HostedAuthoringBinding, job: AuthoringJobRecord, on transaction: any Database
    ) async throws {
        let target = binding.target
        guard job.baseRevision == target.baseRevision, job.ownerKey == binding.ownerKey, job.digest == binding.sourceSHA256,
              let passages = job.passages, FHIRValidationClient.digest(passages) == binding.passagesSHA256,
              job.reviewSHA256 == binding.previousReviewSHA256, job.workUntil == binding.workUntil,
              let component = try await ComponentRepository(database: transaction).find(id: target.componentID, studyId: target.studyID),
              case .questionnaire(let questionnaire) = component.data,
              FHIRValidationClient.digest(Data(questionnaire.questionnaire.utf8)) == binding.questionnaireSHA256 else {
            throw ServerError.conflict("Hosted candidate inputs changed")
        }
    }

    func prepareHostedDraftAccess(_ stage: DelegationAuthority.Stage) async throws -> DraftAccess {
        try AuthContext.checkIsResearcher()
        return try await authorizationService.delegation.prepare(stage, operation: .edit, requireLiveAuthority: true)
    }

    func refreshHostedDraftAccess(_ access: DraftAccess, stage: DelegationAuthority.Stage) async throws -> DraftAccess {
        guard let request = access.request else { throw ServerError.forbidden }
        return try await authorizationService.delegation.prepare(stage, operation: .edit, requireLiveAuthority: true, context: request)
    }

    func prepareHostedCandidateAccess(_ hosted: HostedCandidateContext?) async throws -> HostedCandidateAccess? {
        guard let hosted else {
            return nil
        }
        return try await .init(context: hosted, draft: prepareHostedDraftAccess(.apply))
    }

    func requireHostedCandidate(
        _ access: HostedCandidateAccess?, study: Study, job: AuthoringJobRecord, on transaction: any Database
    ) async throws {
        guard let access else {
            return
        }
        let claim = access.context.claim
        try await Self.requireHostedInputs(claim.binding, job: job, on: transaction)
        let current = try await access.context.connections.approvedCredential(
            groupID: study.$group.id, connectionID: claim.credential.connectionID, on: transaction
        ) { database, refresh in
            try Task.checkCancellation()
            let current = refresh ? try await self.refreshHostedDraftAccess(access.draft, stage: .apply) : access.draft
            let actor = try await self.authorizationService.delegation.recheck(
                current, stage: .apply, study: study, on: database, requireStableTeamIdentity: true
            )
            guard try Self.authoringOwner(actor) == claim.binding.ownerKey else { throw ServerError.forbidden }
            return actor
        }
        guard Self.sameHostedCredential(current, claim.credential) else {
            throw ServerError.conflict("Hosted candidate authorization changed")
        }
        try await HostedAuthoringUsage.requirePermit(
            claim.reservation, for: .candidate, credential: current, binding: claim.binding, on: transaction
        )
        try job.requireOpen()
    }

    /// The caller captures the verified context before scheduling the Grove worker.
    func authorizeHostedDispatch(
        _ context: HostedCandidateContext, handoff: @escaping HostedAuthoringDispatchGate.Handoff = {}
    ) async throws {
        let claim = context.claim
        let target = claim.binding.target
        let database = repository.database
        guard !database.inTransaction else { throw AuditError.disclosureInsideTransaction }
        let access = try await prepareHostedDraftAccess(.execution)
        try await database.transaction { transaction in
            let study = try await self.repository.lockStudy(id: target.studyID, on: transaction)
            let authorize: @Sendable (any Database, Bool) async throws -> AuditEvent.Context = { database, refresh in
                try Task.checkCancellation()
                let current = refresh ? try await self.refreshHostedDraftAccess(access, stage: .execution) : access
                let actor = try await self.authorizationService.delegation.recheck(
                    current, stage: .execution, study: study, on: database, requireStableTeamIdentity: true
                )
                guard try Self.authoringOwner(actor) == claim.binding.ownerKey else { throw ServerError.forbidden }
                return actor
            }
            let actor = try await authorize(transaction, false)
            let owner = try Self.authoringOwner(actor)
            try await Self.lockHostedAuthoringJob(target, owner: owner, on: transaction)
            let job = try await Self.job(id: target.jobID, study: target.studyID, owner: owner, on: transaction)
            try study.requireDraftRevision(target.baseRevision)
            guard job.status == .extracted, job.appliedRevision == nil,
                  job.leaseUntil.map({ $0 <= Date() }) ?? true else {
                throw ServerError.conflict("Hosted authoring job changed")
            }
            try await Self.requireHostedInputs(claim.binding, job: job, on: transaction)
            let current = try await context.connections.approvedCredential(
                groupID: study.$group.id, connectionID: claim.credential.connectionID, on: transaction, authorize: authorize
            )
            guard Self.sameHostedCredential(current, claim.credential) else {
                throw ServerError.conflict("Hosted dispatch authorization changed")
            }
            try await HostedAuthoringUsage.requirePermit(
                claim.reservation, for: .dispatch, credential: current, binding: claim.binding, on: transaction
            )
            try job.requireOpen()
            try await handoff()
        }
    }
}
