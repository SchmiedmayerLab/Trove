// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Crypto
import Fluent
import Foundation
import TroveAPIServer


struct AuditedJobResult<Value: Sendable>: Sendable {
    let value: Value
    let target: UUID
    let revision: UUID
    let action: AuditEvent.Action
    let disclosureVersion: String?

    init(_ value: Value, _ job: AuthoringJobRecord, _ action: AuditEvent.Action, alsoDiscloses: Bool = false) throws {
        self.value = value
        self.target = try job.requireId()
        self.revision = job.baseRevision
        self.action = action
        // Bind the disclosed review to its base revision without recording any candidate content.
        if action.isDisclosure || alsoDiscloses {
            let baseVersion = job.baseRevision.uuidString
            self.disclosureVersion = job.reviewSHA256.map { "\(baseVersion)/\($0)" } ?? baseVersion
        } else {
            self.disclosureVersion = nil
        }
    }
}


extension StudyService {
    private struct Extraction: Sendable {
        let source: Data
        let format: Components.Schemas.AuthoringFormat
        let attempt: UUID
    }

    private enum ExtractionStart: Sendable {
        case work(Extraction)
        case existing(Components.Schemas.AuthoringJob)
    }

    static func authoringOwner(_ audit: AuditEvent.Context) throws -> String {
        let identity = [audit.actor.issuer, audit.actor.subject, audit.executingClientID, audit.delegationID?.uuidString]
        return authoringDigest(try JSONEncoder().encode(identity))
    }

    private static func authoringDigest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func job(id: UUID, study: UUID, owner: String, on transaction: any Database) async throws -> AuthoringJobRecord {
        let matching = AuthoringJobRecord.query(on: transaction)
            .filter(\.$id == id)
            .filter(\.$studyID == study)
            .filter(\.$ownerKey == owner)
        guard let job = try await matching.first() else {
            throw ServerError.notFound("Authoring job not found")
        }
        return job
    }

    private static func requireCapacity(studyID: UUID, on transaction: any Database) async throws {
        // Expiration blocks work, but only erasure frees a retained source slot.
        let retained = try await AuthoringJobRecord.query(on: transaction)
            .filter(\.$studyID == studyID)
            .filter(\.$source != nil)
            .count()
        guard retained < 64 else { throw ServerError.conflict("Study authoring job limit reached") }
    }

    /// Unapplied jobs keep their document only while they accept work; an applied job keeps it as the source of its
    /// instrument. Erases the documents of up to `limit` expired jobs and returns how many it erased.
    static func eraseExpiredAuthoringSources(on database: any Database, limit: Int = 256) async throws -> Int {
        try await database.transaction { transaction in
            let now = Date()
            let jobIDs: [UUID] = try await expirableJobs(on: transaction, at: now).limit(limit).all(\.$id)
            guard !jobIDs.isEmpty else {
                return 0
            }
            // Recheck eligibility in the write so an overlapping apply or cancellation wins if it committed first.
            try await expirableJobs(on: transaction, at: now)
                .filter(\.$id ~~ jobIDs)
                .set(\.$status, to: .expired)
                .set(\.$source, to: nil)
                .set(\.$passages, to: nil)
                .set(\.$candidate, to: nil)
                .set(\.$attempt, to: nil)
                .set(\.$leaseUntil, to: nil)
                .update()
            return jobIDs.count
        }
    }

    private static func expirableJobs(on database: any Database, at instant: Date) -> QueryBuilder<AuthoringJobRecord> {
        AuthoringJobRecord.query(on: database)
            .filter(\.$workUntil <= instant)
            .filter(\.$status !~ AuthoringJobRecord.erasedStates)
            .filter(\.$appliedRevision == nil)
    }

    /// Enforce the retention deadline on disclosure even between background sweeps.
    private static func expireForDisclosure(_ job: AuthoringJobRecord, on transaction: any Database) async throws {
        guard job.workUntil <= Date(), job.appliedRevision == nil, !job.isErased else {
            return
        }
        job.erase(as: .expired)
        try await job.update(on: transaction)
    }

    /// Ends every unapplied job that runs under a delegation in the transaction that revokes it, erases its document
    /// and audits each job with the revoker's context. Every job step rechecks the grant under the same study lock,
    /// so no step of these jobs runs after the revocation commits. Applied jobs keep their outcome. The study's
    /// retained-source limit bounds the number of jobs.
    static func revokeAuthoringJobs(
        delegationID: UUID, study: Study, at revokedAt: Date, audit: AuditEvent.Context, on transaction: any Database
    ) async throws {
        guard transaction.inTransaction else { throw AuditError.transactionRequired }
        let studyID = try study.requireId()
        let jobs = try await AuthoringJobRecord.query(on: transaction)
            .filter(\.$studyID == studyID)
            .filter(\.$delegationID == delegationID)
            .filter(\.$status !~ AuthoringJobRecord.erasedStates)
            .filter(\.$appliedRevision == nil)
            .all()
        for job in jobs {
            job.erase(as: .revoked)
            job.revokedAt = revokedAt
            try await job.update(on: transaction)
            try await AuditRepository.recordMutation(AuditEvent(
                context: audit,
                action: .authoringJobRevoked,
                scope: .study(studyID: studyID, groupID: study.$group.id),
                target: .init(id: job.requireId(), version: job.baseRevision.uuidString)
            ), on: transaction)
        }
    }

    func authoringTransaction<Value: Sendable>(
        studyID: UUID,
        permission: DraftPermission,
        operation: @escaping @Sendable (Study, String, any Database) async throws -> AuditedJobResult<Value>
    ) async throws -> Value {
        try await verifiedAuthoringTransaction(studyID: studyID, permission: permission) { study, audit, transaction in
            try await operation(study, Self.authoringOwner(audit), transaction)
        }
    }

    /// Runs a job operation with the audit context that the recheck verified for this transaction.
    func verifiedAuthoringTransaction<Value: Sendable>(
        studyID: UUID,
        permission: DraftPermission,
        operation: @escaping @Sendable (Study, AuditEvent.Context, any Database) async throws -> AuditedJobResult<Value>
    ) async throws -> Value {
        guard !repository.database.inTransaction else { throw AuditError.disclosureInsideTransaction }
        let stage: DelegationAuthority.Stage = permission == .inspect ? .disclosure : .apply
        let access = try await authorizationService.delegation.prepare(stage, operation: permission, requireLiveAuthority: true)
        return try await repository.database.transaction { transaction in
            let study = try await self.repository.lockStudy(id: studyID, on: transaction)
            let audit = try await self.authorizationService.delegation.recheck(access, stage: stage, study: study, on: transaction)
            let outcome = try await operation(study, audit, transaction)
            let scope = AuditEvent.Scope.study(studyID: studyID, groupID: study.$group.id)
            if !outcome.action.isDisclosure {
                let target = AuditEvent.Target(id: outcome.target, version: outcome.revision.uuidString)
                try await AuditRepository.recordMutation(
                    AuditEvent(context: audit, action: outcome.action, scope: scope, target: target), on: transaction
                )
            }
            if let version = outcome.disclosureVersion {
                let target = AuditEvent.Target(id: outcome.target, version: version)
                try await AuditRepository.recordDisclosureIntent(
                    AuditEvent(context: audit, action: .authoringJobDisclosure, scope: scope, target: target), on: transaction
                )
            }
            return outcome.value
        }
    }

    func createAuthoringJob(
        studyID: UUID, revision: UUID, input: Components.Schemas.AuthoringSourceInput
    ) async throws -> Components.Schemas.AuthoringJob {
        try await verifiedAuthoringTransaction(studyID: studyID, permission: .edit) { study, audit, transaction in
            let owner = try Self.authoringOwner(audit)
            let requestID = try input.requestId.requireId()
            guard input.sourceBase64.utf8.count <= 349_528, let source = Data(base64Encoded: input.sourceBase64),
                  (1...262_144).contains(source.count) else { throw ServerError.badRequest("Invalid document size or encoding") }
            let digest = Self.authoringDigest(source)
            let retries = AuthoringJobRecord.query(on: transaction)
                .filter(\.$studyID == studyID)
                .filter(\.$ownerKey == owner)
                .filter(\.$requestID == requestID)
            if let existing = try await retries.first() {
                guard existing.digest == digest, existing.baseRevision == revision, existing.format == input.format else {
                    throw ServerError.conflict("Request ID already used with different input")
                }
                try await Self.expireForDisclosure(existing, on: transaction)
                return try .init(existing.response(), existing, .authoringJobDisclosure)
            }
            try study.requireDraftRevision(revision)
            try await Self.requireCapacity(studyID: studyID, on: transaction)
            let job = AuthoringJobRecord()
            job.id = UUID()
            job.studyID = studyID
            job.ownerKey = owner
            job.delegationID = audit.delegationID
            job.requestID = requestID
            job.baseRevision = revision
            job.status = .queued
            job.workUntil = Date().addingTimeInterval(86_400)
            job.source = source
            job.format = input.format
            job.digest = digest
            try await job.create(on: transaction)
            return try .init(job.response(), job, .authoringJobCreated)
        }
    }

    func readAuthoringJob(studyID: UUID, id: UUID, cancel: Bool) async throws -> Components.Schemas.AuthoringJob {
        try await authoringTransaction(studyID: studyID, permission: cancel ? .edit : .inspect) { _, owner, transaction in
            let job = try await Self.job(id: id, study: studyID, owner: owner, on: transaction)
            try await Self.expireForDisclosure(job, on: transaction)
            if cancel && !job.isErased {
                guard job.appliedRevision == nil else { throw ServerError.conflict("Candidate already applied") }
                job.erase(as: .cancelled)
                try await job.update(on: transaction)
                return try .init(job.response(), job, .authoringJobCancelled)
            }
            return try .init(job.response(), job, .authoringJobDisclosure)
        }
    }

    /// The recorded outcome of a job that ended with its delegation. Only interactive researchers with read authority
    /// on the study can read it, which includes the grantor while they hold it. The job's document and results
    /// stay erased, and the revoked client and every other delegated caller are denied.
    func readAuthoringJobRevocation(studyID: UUID, id: UUID) async throws -> Components.Schemas.AuthoringJobRevocation {
        _ = try AuthContext.checkIsResearcher()
        return try await authoringTransaction(studyID: studyID, permission: .inspect) { _, _, transaction in
            let revoked = AuthoringJobRecord.query(on: transaction)
                .filter(\.$id == id)
                .filter(\.$studyID == studyID)
                .filter(\.$status == .revoked)
            guard let job = try await revoked.first(), let delegationID = job.delegationID, let revokedAt = job.revokedAt else {
                throw ServerError.notFound("Revoked authoring job not found")
            }
            let outcome = try Components.Schemas.AuthoringJobRevocation(
                id: job.requireId().uuidString, status: .revoked, delegationId: delegationID.uuidString, revokedAt: revokedAt
            )
            return try .init(outcome, job, .authoringJobDisclosure)
        }
    }

    func extractAuthoringJob(studyID: UUID, id: UUID) async throws -> Components.Schemas.AuthoringJob {
        let start: ExtractionStart = try await authoringTransaction(studyID: studyID, permission: .edit) { study, owner, transaction in
            let job = try await Self.job(id: id, study: studyID, owner: owner, on: transaction)
            guard !job.isErased else { throw ServerError.conflict("Authoring job cancelled, expired or revoked") }
            try study.requireDraftRevision(job.baseRevision)
            if job.status == .extracted || job.status == .unsupported {
                try await Self.expireForDisclosure(job, on: transaction)
                return try .init(.existing(job.response()), job, .authoringJobDisclosure)
            }
            guard job.leaseUntil.map({ $0 <= Date() }) ?? true else { throw ServerError.conflict("Extraction in progress") }
            try job.requireOpen()
            let source = try job.verifiedSource()
            let attempt = UUID()
            job.status = .extracting
            job.attempt = attempt
            job.leaseUntil = Date().addingTimeInterval(60)
            try await job.update(on: transaction)
            return try .init(.work(Extraction(source: source, format: job.format, attempt: attempt)), job, .authoringJobExtraction)
        }
        switch start {
        case .existing(let job): return job
        case .work(let work):
            let result = try await authoringExtractor.run(work.source, work.format)
            try await self.finishExtraction(result, studyID: studyID, id: id, attempt: work.attempt)
            return try await readAuthoringJob(studyID: studyID, id: id, cancel: false)
        }
    }

    private func finishExtraction(
        _ result: DocumentExtraction, studyID: UUID, id: UUID, attempt: UUID
    ) async throws {
        let _: Void = try await authoringTransaction(studyID: studyID, permission: .edit) { study, owner, transaction in
            let job = try await Self.job(id: id, study: studyID, owner: owner, on: transaction)
            try study.requireDraftRevision(job.baseRevision)
            guard job.status == .extracting, job.attempt == attempt, let deadline = job.leaseUntil, deadline > Date() else {
                throw ServerError.conflict("Extraction superseded or cancelled")
            }
            try job.requireOpen()
            _ = try job.verifiedSource()
            switch result {
            case .unsupported:
                job.status = .unsupported
                job.passages = nil
            case let .extracted(passages, identity):
                job.status = .extracted
                job.passages = try JSONEncoder().encode(AuthoringJobRecord.PassageMap(passages: passages, extractorIdentity: identity))
            }
            job.attempt = nil
            job.leaseUntil = nil
            try await job.update(on: transaction)
            return try .init((), job, .authoringJobCompleted)
        }
    }
}
