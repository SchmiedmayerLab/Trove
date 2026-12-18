// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import FluentPostgresDriver
import FluentSQLiteDriver
import Foundation
import SQLKit
import TroveAPIServer


extension StudyService {
    struct HostedAuthoringTarget: Sendable, Equatable {
        let studyID: UUID
        let jobID: UUID
        /// Stable logical generation request ID used by the reservation store.
        var requestID: UUID
        let baseRevision: UUID
        let componentID: UUID
    }

    struct HostedAuthoringBinding: Sendable, Equatable {
        var target: HostedAuthoringTarget
        let ownerKey: String
        let questionnaireSHA256: String
        let sourceSHA256: String
        let passagesSHA256: String
        let previousReviewSHA256: String?
        let workUntil: Date
    }

    struct HostedAuthoringMeasurement: Sendable {
        fileprivate let binding: HostedAuthoringBinding
        let format: Components.Schemas.AuthoringFormat
        let passageJSONBytes: Int
        let sourceBytes: Int

        fileprivate init(binding: HostedAuthoringBinding, format: Components.Schemas.AuthoringFormat, passageJSONBytes: Int, sourceBytes: Int) {
            self.binding = binding
            self.format = format
            self.passageJSONBytes = passageJSONBytes
            self.sourceBytes = sourceBytes
        }
    }

    struct HostedAuthoringClaim: Sendable {
        let credential: InferenceConnectionService.ApprovedCredential
        let reservation: HostedAuthoringUsage.Reservation
        let route: HostedAuthoringRoute
        let budget: HostedAuthoringInference.Budget
        fileprivate let input: HostedAuthoringInput

        var binding: HostedAuthoringBinding { input.measurement.binding }
        var format: Components.Schemas.AuthoringFormat { input.measurement.format }
        var source: Data { input.source }
        var passages: Data { input.passages }
    }

    struct HostedCandidateContext: Sendable {
        let claim: HostedAuthoringClaim
        let connections: InferenceConnectionService
    }

    fileprivate struct HostedAuthoringInput: Sendable {
        let measurement: HostedAuthoringMeasurement
        let source: Data
        let passages: Data
    }

    static func sameHostedCredential(
        _ first: InferenceConnectionService.ApprovedCredential, _ second: InferenceConnectionService.ApprovedCredential
    ) -> Bool {
        first.approvalID == second.approvalID && first.routeID.utf8.elementsEqual(second.routeID.utf8)
            && first.routeGeneration == second.routeGeneration && first.routeRevision.utf8.elementsEqual(second.routeRevision.utf8)
            && first.groupID == second.groupID && first.connectionID == second.connectionID
            && first.selectionID == second.selectionID && first.source.matches(second.source)
    }

    static func lockHostedAuthoringJob(
        _ target: HostedAuthoringTarget, owner: String, on transaction: any Database
    ) async throws {
        guard transaction.inTransaction else { throw AuditError.transactionRequired }
        guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
        let query: SQLQueryString = """
            SELECT id, COALESCE(length(source_bytes), 0) AS source_size, COALESCE(length(passages), 0) AS passage_size
            FROM authoring_jobs
            WHERE id = \(bind: target.jobID) AND study_id = \(bind: target.studyID) AND owner_key = \(bind: owner)
            """
        let row: (any SQLRow)?
        if transaction is any PostgresDatabase {
            row = try await sql.raw(query + " FOR UPDATE").first()
        } else if transaction is any SQLiteDatabase {
            // The study lock already holds SQLite's writer lock for this transaction.
            row = try await sql.raw(query).first()
        } else {
            throw AuditError.unsupportedDatabase
        }
        guard let row else { throw ServerError.notFound("Authoring job not found") }
        let sourceSize = try row.decode(column: "source_size", as: Int.self)
        let passageSize = try row.decode(column: "passage_size", as: Int.self)
        guard (1...262_144).contains(sourceSize), (1...2_097_152).contains(passageSize) else {
            throw ServerError.conflict("Authoring job requires a bounded source and extracted passages")
        }
    }

    private static func hostedAuthoringInput(
        _ target: HostedAuthoringTarget, study: Study, owner: String, on transaction: any Database
    ) async throws -> HostedAuthoringInput {
        try study.requireDraftRevision(target.baseRevision)
        let job = try await Self.job(id: target.jobID, study: target.studyID, owner: owner, on: transaction)
        try job.requireOpen()
        guard job.baseRevision == target.baseRevision, job.status == .extracted, job.appliedRevision == nil,
              job.leaseUntil.map({ $0 <= Date() }) ?? true,
              let passages = job.passages else {
            throw ServerError.conflict("Authoring job is unavailable for hosted review")
        }
        let source = try job.verifiedSource()
        let extracted = try JSONDecoder().decode(AuthoringJobRecord.PassageMap.self, from: passages).passages
        guard (1...2048).contains(extracted.count), extracted.allSatisfy({ !$0.location.isEmpty && !$0.text.isEmpty }) else {
            throw ServerError.conflict("Authoring job requires extracted passages")
        }
        guard let component = try await ComponentRepository(database: transaction).find(id: target.componentID, studyId: target.studyID),
              case .questionnaire(let questionnaire) = component.data else {
            throw ServerError.notFound("Questionnaire component not found")
        }
        let binding = HostedAuthoringBinding(
            target: target,
            ownerKey: owner,
            questionnaireSHA256: FHIRValidationClient.digest(Data(questionnaire.questionnaire.utf8)),
            sourceSHA256: job.digest,
            passagesSHA256: FHIRValidationClient.digest(passages),
            previousReviewSHA256: job.reviewSHA256,
            workUntil: job.workUntil
        )
        let measurement = HostedAuthoringMeasurement(
            binding: binding, format: job.format, passageJSONBytes: passages.count, sourceBytes: source.count
        )
        return HostedAuthoringInput(measurement: measurement, source: source, passages: passages)
    }

    /// Sizes the stored input inside the service. The result is suitable for budgeting only.
    /// Byte counts cover the stored passage JSON and raw document. The transport owns prompt and envelope overhead.
    func measureHostedAuthoringInput(_ target: HostedAuthoringTarget) async throws -> HostedAuthoringMeasurement {
        let database = repository.database
        guard !database.inTransaction else { throw AuditError.disclosureInsideTransaction }
        let access = try await prepareHostedDraftAccess(.admission)
        return try await database.transaction { transaction in
            try await TeamRows.useReadCommitted(on: transaction)
            let study = try await self.repository.lockStudy(id: target.studyID, on: transaction)
            let actor = try await self.authorizationService.delegation.recheck(
                access, stage: .admission, study: study, on: transaction
            )
            let owner = try Self.authoringOwner(actor)
            try await Self.lockHostedAuthoringJob(target, owner: owner, on: transaction)
            let input = try await Self.hostedAuthoringInput(target, study: study, owner: owner, on: transaction)
            return input.measurement
        }
    }

    /// Commits the exclusive dispatch reservation and disclosure audit before returning any input bytes.
    /// Only the accounting store can issue a permit for the exact logical dispatch.
    func claimHostedAuthoringInput(
        _ measurement: HostedAuthoringMeasurement,
        connectionID: UUID,
        connections: InferenceConnectionService,
        after previous: HostedAuthoringClaim? = nil,
        correctionsNeeded: Int = 0
    ) async throws -> HostedAuthoringClaim {
        let database = repository.database
        guard !database.inTransaction else { throw AuditError.disclosureInsideTransaction }
        guard (previous != nil) == (correctionsNeeded > 0) else { throw HostedAuthoringUsage.Failure.unavailable }
        let binding = try measurement.binding.forDispatch(after: previous)
        let target = binding.target
        let access = try await prepareHostedDraftAccess(.admission)
        guard let request = access.request, try Self.authoringOwner(request.auditContext) == binding.ownerKey else {
            throw ServerError.forbidden
        }
        return try await database.transaction { transaction in
            try await TeamRows.useReadCommitted(on: transaction)
            let study = try await self.repository.lockStudy(id: target.studyID, on: transaction)
            let authorize: @Sendable (any Database, Bool) async throws -> AuditEvent.Context = { transaction, refresh in
                try Task.checkCancellation()
                let current = refresh ? try await self.refreshHostedDraftAccess(access, stage: .admission) : access
                let actor = try await self.authorizationService.delegation.recheck(
                    current, stage: .admission, study: study, on: transaction
                )
                guard try Self.authoringOwner(actor) == binding.ownerKey else { throw ServerError.forbidden }
                return actor
            }
            _ = try await authorize(transaction, false)
            try await Self.lockHostedAuthoringJob(target, owner: binding.ownerKey, on: transaction)
            let input = try await Self.hostedAuthoringInput(target, study: study, owner: binding.ownerKey, on: transaction)
            guard input.measurement.binding == binding, input.measurement.format == measurement.format else {
                throw ServerError.conflict("Hosted authoring inputs changed")
            }
            let credential = try await connections.approvedCredential(
                groupID: study.$group.id, connectionID: connectionID, on: transaction, authorize: authorize
            )
            let route = try connections.hostedAuthoringRoute(for: credential)
            try Task.checkCancellation()
            try binding.requireOpen()
            try await previous?.requireContinuation(credential, on: transaction)
            let (reservation, budget) = try await binding.reserve(
                route.budget, credential: credential, correctionsNeeded: correctionsNeeded, on: transaction
            ) { try await authorize(transaction, true) }
            // Reservation and audit can wait. Recheck timed authority and the exact approved version before commit.
            let current = try await connections.approvedCredential(
                groupID: study.$group.id, connectionID: connectionID, on: transaction, authorize: authorize
            )
            guard Self.sameHostedCredential(credential, current), binding.workUntil > Date() else {
                throw ServerError.conflict("Hosted authoring authority expired or changed")
            }
            try Task.checkCancellation()
            return HostedAuthoringClaim(credential: credential, reservation: reservation, route: route, budget: budget, input: input)
        }
    }
}


extension StudyService.HostedAuthoringBinding {
    fileprivate func forDispatch(after previous: StudyService.HostedAuthoringClaim?) throws -> Self {
        guard let previous else {
            return self
        }
        var binding = self
        binding.target.requestID = previous.binding.target.requestID
        guard binding == previous.binding else { throw HostedAuthoringUsage.Failure.unavailable }
        // An immutable audit ID identifies exactly one continuation of the preceding dispatch.
        binding.target.requestID = previous.reservation.auditID
        return binding
    }

    fileprivate func reserve(
        _ limit: HostedAuthoringInference.Budget,
        credential: InferenceConnectionService.ApprovedCredential,
        correctionsNeeded: Int,
        on transaction: any Database,
        authorize: @Sendable () async throws -> AuditEvent.Context
    ) async throws -> (HostedAuthoringUsage.Reservation, HostedAuthoringInference.Budget) {
        let budget = try await HostedAuthoringUsage.remainingBudget(
            limit, binding: self, credential: credential, correctionsNeeded: correctionsNeeded, on: transaction
        )
        let tokens = HostedAuthoringUsage.Tokens(input: Int64(budget.inputTokens), output: Int64(budget.outputTokens))
        let reservation = try await HostedAuthoringUsage.reserve(
            tokens, credential: credential, binding: self, on: transaction, authorize: authorize
        )
        return (reservation, budget)
    }

    fileprivate func requireOpen() throws {
        guard workUntil > Date() else { throw ServerError.conflict("Authoring job expired") }
    }
}


extension StudyService.HostedAuthoringClaim {
    fileprivate func requireContinuation(_ current: InferenceConnectionService.ApprovedCredential, on transaction: any Database) async throws {
        guard StudyService.sameHostedCredential(credential, current) else { throw HostedAuthoringUsage.Failure.unavailable }
        try await HostedAuthoringUsage.requirePermit(reservation, for: .candidate, credential: current, binding: binding, on: transaction)
    }
}
