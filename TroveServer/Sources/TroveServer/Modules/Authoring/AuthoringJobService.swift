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
            try await erase(expirableJobs(on: transaction, at: now).filter(\.$id ~~ jobIDs), as: .expired)
            return jobIDs.count
        }
    }

    /// Cancels up to `limit` jobs that are not applied, erases their documents and records one audit event for each.
    /// Returns how many it erased. After a restore the replaced database may have dispatched any of them.
    static func eraseUnappliedAuthoringJobs(
        auditContext: AuditEvent.Context, on transaction: any Database, limit: Int = 256
    ) async throws -> Int {
        guard transaction.inTransaction else { throw AuditError.transactionRequired }
        let jobs = try await unappliedJobs(on: transaction)
            .field(\.$id)
            .field(\.$studyID)
            .field(\.$baseRevision)
            .limit(limit)
            .all()
        guard !jobs.isEmpty else {
            return 0
        }
        try await erase(unappliedJobs(on: transaction).filter(\.$id ~~ jobs.map { try $0.requireId() }), as: .cancelled)
        let studies = try await Study.query(on: transaction)
            .filter(\.$id ~~ Set(jobs.map(\.studyID)))
            .field(\.$id)
            .field(\.$group.$id)
            .all()
        let groups = try Dictionary(uniqueKeysWithValues: studies.map { try ($0.requireId(), $0.$group.id) })
        for job in jobs {
            let event = AuditEvent(
                context: auditContext,
                action: .authoringJobCancelled,
                scope: .study(studyID: job.studyID, groupID: groups[job.studyID]),
                target: .init(id: try job.requireId(), version: job.baseRevision.uuidString)
            )
            try await AuditRepository.recordMutation(event, on: transaction)
        }
        return jobs.count
    }

    /// The set-based form of `AuthoringJobRecord.erase(as:)`.
    private static func erase(_ jobs: QueryBuilder<AuthoringJobRecord>, as state: Components.Schemas.AuthoringState) async throws {
        try await jobs
            .set(\.$status, to: state)
            .set(\.$source, to: nil)
            .set(\.$passages, to: nil)
            .set(\.$candidate, to: nil)
            .set(\.$attempt, to: nil)
            .set(\.$leaseUntil, to: nil)
            .update()
    }

    private static func expirableJobs(on database: any Database, at instant: Date) -> QueryBuilder<AuthoringJobRecord> {
        unappliedJobs(on: database).filter(\.$workUntil <= instant)
    }

    private static func unappliedJobs(on database: any Database) -> QueryBuilder<AuthoringJobRecord> {
        AuthoringJobRecord.query(on: database)
            .filter(\.$status !~ [.cancelled, .expired])
            .filter(\.$appliedRevision == nil)
    }

    /// Enforce the retention deadline on disclosure even between background sweeps.
    private static func expireForDisclosure(_ job: AuthoringJobRecord, on transaction: any Database) async throws {
        guard job.workUntil <= Date(), job.appliedRevision == nil, job.status != .expired, job.status != .cancelled else {
            return
        }
        job.erase(as: .expired)
        try await job.update(on: transaction)
    }

    /// Reads disclose and writes apply, unless `stage` names the stage.
    func authoringTransaction<Value: Sendable>(
        studyID: UUID,
        permission: DraftPermission,
        stage: DelegationAuthority.Stage? = nil,
        operation: @escaping @Sendable (Study, String, any Database) async throws -> AuditedJobResult<Value>
    ) async throws -> Value {
        guard !repository.database.inTransaction else { throw AuditError.disclosureInsideTransaction }
        let stage = stage ?? (permission == .inspect ? .disclosure : .apply)
        let access = try await authorizationService.delegation.prepare(stage, operation: permission, requireLiveAuthority: true)
        return try await repository.database.transaction { transaction in
            try await TeamRows.useReadCommitted(on: transaction)
            let study = try await self.repository.lockStudy(id: studyID, on: transaction)
            let audit = try await self.authorizationService.delegation.recheck(access, stage: stage, study: study, on: transaction)
            let owner = try Self.authoringOwner(audit)
            let outcome = try await operation(study, owner, transaction)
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
        try await authoringTransaction(studyID: studyID, permission: .edit) { study, owner, transaction in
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

    /// Jobs belong to their owner. The owner cancels a job also after losing edit access, as with an own delegation.
    func readAuthoringJob(studyID: UUID, id: UUID, cancel: Bool) async throws -> Components.Schemas.AuthoringJob {
        try await authoringTransaction(studyID: studyID, permission: .inspect, stage: cancel ? .apply : .disclosure) { _, owner, transaction in
            let job = try await Self.job(id: id, study: studyID, owner: owner, on: transaction)
            try await Self.expireForDisclosure(job, on: transaction)
            if cancel && job.status != .cancelled && job.status != .expired {
                guard job.appliedRevision == nil else { throw ServerError.conflict("Candidate already applied") }
                job.erase(as: .cancelled)
                try await job.update(on: transaction)
                return try .init(job.response(), job, .authoringJobCancelled)
            }
            return try .init(job.response(), job, .authoringJobDisclosure)
        }
    }

    func extractAuthoringJob(studyID: UUID, id: UUID) async throws -> Components.Schemas.AuthoringJob {
        let start: ExtractionStart = try await authoringTransaction(studyID: studyID, permission: .edit) { study, owner, transaction in
            let job = try await Self.job(id: id, study: studyID, owner: owner, on: transaction)
            guard job.status != .cancelled, job.status != .expired else { throw ServerError.conflict("Authoring job cancelled or expired") }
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
