// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import FluentPostgresDriver
import FluentSQLiteDriver
import Foundation
import SQLKit


enum HostedAuthoringUsage {
    struct Tokens: Sendable {
        let input: Int64
        let output: Int64

        var isReservation: Bool { (1...Int64(Int32.max)).contains(input) && (1...Int64(Int32.max)).contains(output) }
    }

    private struct Intent: Sendable {
        let auditID: UUID
        let credential: InferenceConnectionService.ApprovedCredential
        let binding: StudyService.HostedAuthoringBinding
        let proof: LedgerSettlementProof
    }

    struct Reservation: Sendable {
        let auditID: UUID
        let proof: LedgerSettlementProof
    }

    enum PermitUse: Sendable {
        case dispatch
        case candidate
    }

    enum Settlement: Sendable {
        /// Positive proof that no upstream request could have started.
        case notSent
        /// Terminal usage for the only possible upstream request.
        case measured(Tokens)
        case uncertainOverrun(input: Int64?, output: Int64?)
    }

    enum Failure: Error, Equatable {
        case invalidBudget
        case exhausted
        case unavailable
    }

    /// SQLite callers already hold the writer lock.
    static func lockAllowance(_ id: String, on transaction: any Database, sql: any SQLDatabase) async throws {
        if transaction is any PostgresDatabase {
            let acquired = try await sql.raw("""
                SELECT pg_catalog.pg_advisory_xact_lock(
                    pg_catalog.hashtextextended(\(bind: "trove-hosted-authoring-budget:" + id), 0)
                )
                WHERE pg_catalog.current_setting('transaction_isolation') = 'read committed'
                """)
                .first()
            guard acquired != nil else { throw Failure.unavailable }
        } else if !(transaction is any SQLiteDatabase) {
            throw Failure.unavailable
        }
    }

    /// The approved operator allowance and its limits come from the registered configuration.
    /// Fields have fixed UUID/digest spellings or decimal token counts. The job ID and scope are in the audit event.
    static func disclosureBinding(
        _ binding: StudyService.HostedAuthoringBinding,
        credential: InferenceConnectionService.ApprovedCredential,
        tokens: Tokens,
        proof: LedgerSettlementProof
    ) -> String {
        let target = binding.target
        let fields = [
            target.baseRevision.uuidString.lowercased(), target.requestID.uuidString.lowercased(), target.componentID.uuidString.lowercased(),
            binding.sourceSHA256, binding.passagesSHA256, binding.questionnaireSHA256, binding.previousReviewSHA256 ?? "",
            credential.approvalID.uuidString.lowercased(), credential.source.revision.uuidString.lowercased(),
            String(tokens.input), String(tokens.output), proof.digest
        ]
        let selection = InferenceLedgerSchema.selectionAuditSuffix(credential.selectionID, assignmentID: credential.source.assignmentID)
        return fields.joined(separator: "/") + selection
    }

    private static func lockedAllowance(
        for credential: InferenceConnectionService.ApprovedCredential, on transaction: any Database, sql: any SQLDatabase
    ) async throws -> String {
        let registration = try await sql.raw("""
            SELECT upstream_allowance_id FROM inference_route_registrations
            WHERE route_id = \(bind: credential.routeID) AND generation = \(bind: credential.routeGeneration)
                AND route_revision = \(bind: credential.routeRevision) AND NOT retired
            """)
            .first()
        guard let registration else { throw Failure.unavailable }
        let allowanceID = try registration.decode(column: "upstream_allowance_id", as: String.self)
        try await lockAllowance(allowanceID, on: transaction, sql: sql)
        return allowanceID
    }

    static func reserve(
        _ tokens: Tokens,
        credential: InferenceConnectionService.ApprovedCredential,
        binding: StudyService.HostedAuthoringBinding,
        on transaction: any Database,
        authorize: @Sendable () async throws -> AuditEvent.Context
    ) async throws -> Reservation {
        guard transaction.inTransaction, let sql = transaction as? any SQLDatabase else { throw Failure.unavailable }
        guard tokens.isReservation else { throw Failure.invalidBudget }
        let locked = await Result { try await lockedAllowance(for: credential, on: transaction, sql: sql) }
        let actor = try await authorize()
        let allowanceID = try locked.get()
        let target = binding.target
        let proof = LedgerSettlementProof()
        let dispatch = disclosureBinding(binding, credential: credential, tokens: tokens, proof: proof)
        let audit = AuditEvent(
            context: actor,
            action: .authoringJobDisclosure,
            scope: .study(studyID: target.studyID, groupID: credential.groupID),
            target: .init(id: target.jobID, version: target.baseRevision.uuidString)
        )
        let receipt = try await AuditRepository.recordInferenceDispatch(audit, binding: dispatch, on: transaction)
        let intent = Intent(auditID: receipt.id, credential: credential, binding: binding, proof: proof)
        // The insert guard decides capacity at reservation time. Propagate rejection so the transaction rolls back the audit.
        do {
            return try await insert(tokens, allowanceID: allowanceID, intent: intent, on: sql)
        } catch where isAllowanceExhaustion(error) {
            throw Failure.exhausted
        }
    }

    private static func isAllowanceExhaustion(_ error: any Error) -> Bool {
        switch error {
        case let error as PSQLError:
            return error.code == .server && error.serverInfo?[.sqlState] == "23514"
                && error.serverInfo?[.constraintName] == InferenceLedgerSchema.hostedCapacityConstraint
        case let error as SQLiteError:
            return (error.reason == .constraint || error.reason == .constraintTriggerFailed)
                && error.message == InferenceLedgerSchema.hostedCapacityMessage
        default:
            return false
        }
    }

    private static func insert(
        _ tokens: Tokens, allowanceID: String, intent: Intent, on sql: any SQLDatabase
    ) async throws -> Reservation {
        let (binding, auditID, credential) = (intent.binding, intent.auditID, intent.credential)
        let target = binding.target
        let proof = intent.proof
        // PostgreSQL stamps this in the trigger. SQLite uses the insert statement's clock in both places.
        let reservedAt: SQLQueryString = sql.dialect.name == "postgresql" ? "NULL" : try InferenceConnectionCheckSchema.clock(on: sql)
        let row = try await sql.raw("""
            INSERT INTO hosted_authoring_attempts (
                audit_id, job_id, request_id, component_id, source_digest, passages_digest, questionnaire_digest, previous_review_digest,
                approval_id, credential_id, platform_assignment_id, platform_version_id, credential_selection_audit_id,
                route_id, route_generation, allowance_id, reserved_at, reserved_input, reserved_output, settlement_digest
            ) VALUES (\(bind: auditID), \(bind: target.jobID), \(bind: target.requestID), \(bind: target.componentID),
                \(bind: binding.sourceSHA256), \(bind: binding.passagesSHA256), \(bind: binding.questionnaireSHA256),
                \(bind: binding.previousReviewSHA256), \(bind: credential.approvalID), \(bind: credential.source.teamVersionID),
                \(bind: credential.source.assignmentID), \(bind: credential.source.platformVersionID), \(bind: credential.selectionID),
                \(bind: credential.routeID), \(bind: credential.routeGeneration), \(bind: allowanceID),
                \(reservedAt), \(bind: tokens.input), \(bind: tokens.output), \(bind: proof.digest))
            ON CONFLICT DO NOTHING
            RETURNING audit_id
            """)
            .first()
        // Includes a replay and concurrent generation on the same job. No caller receives a second send permit.
        guard row != nil else { throw Failure.unavailable }
        return .init(auditID: auditID, proof: proof)
    }

    static func requirePermit(
        _ reservation: Reservation,
        for use: PermitUse,
        credential: InferenceConnectionService.ApprovedCredential,
        binding: StudyService.HostedAuthoringBinding,
        on transaction: any Database
    ) async throws {
        guard transaction.inTransaction, let sql = transaction as? any SQLDatabase else { throw Failure.unavailable }
        let target = binding.target
        let accounting: SQLQueryString = switch use {
        case .dispatch: try """
            settled_at IS NULL AND reserved_at > \(InferenceConnectionCheckSchema.clock(on: sql))
                - \(literal: InferenceLedgerSchema.authoringDispatchWindowSeconds)
            """
        case .candidate: "outcome = 'measured' AND measured_input <= reserved_input AND measured_output <= reserved_output"
        }
        let row = try await sql.raw("""
            SELECT audit_id FROM hosted_authoring_attempts
            WHERE audit_id = \(bind: reservation.auditID)
                AND job_id = \(bind: target.jobID) AND request_id = \(bind: target.requestID)
                AND component_id = \(bind: target.componentID) AND source_digest = \(bind: binding.sourceSHA256)
                AND passages_digest = \(bind: binding.passagesSHA256) AND questionnaire_digest = \(bind: binding.questionnaireSHA256)
                AND previous_review_digest IS NOT DISTINCT FROM \(bind: binding.previousReviewSHA256)
                AND approval_id = \(bind: credential.approvalID) AND credential_id IS NOT DISTINCT FROM \(bind: credential.source.teamVersionID)
                AND platform_assignment_id IS NOT DISTINCT FROM \(bind: credential.source.assignmentID)
                AND platform_version_id IS NOT DISTINCT FROM \(bind: credential.source.platformVersionID)
                AND credential_selection_audit_id IS NOT DISTINCT FROM \(bind: credential.selectionID)
                AND route_id = \(bind: credential.routeID) AND route_generation = \(bind: credential.routeGeneration)
                AND \(accounting)
            """)
            .first()
        guard row != nil else { throw Failure.unavailable }
    }

    /// Unknown, partial and interrupted outcomes leave the reservation open and charged in full.
    /// Count a measured overrun in full even though the candidate must then be refused.
    static func settle(_ reservation: Reservation, as settlement: Settlement, on database: any Database) async throws {
        guard !database.inTransaction else { throw Failure.unavailable }
        let outcome: String
        let input: Int64?
        let output: Int64?
        switch settlement {
        case .notSent:
            outcome = "not_sent"
            (input, output) = (0, 0)
        case .measured(let tokens):
            outcome = "measured"
            (input, output) = (tokens.input, tokens.output)
        case let .uncertainOverrun(knownInput, knownOutput):
            outcome = "uncertain"
            (input, output) = (knownInput, knownOutput)
        }
        guard (input ?? 0) >= 0, (output ?? 0) >= 0 else { throw Failure.invalidBudget }
        try await reservation.proof.withSettlement(on: database) { sql, digest in
            try await writeSettlement(reservation, outcome: outcome, tokens: (input, output), digest: digest, on: sql)
        }
    }

    /// Settles every reservation that a restored database still holds as open, in the authoring and connection check
    /// ledgers, and returns how many it settled. The process that held the settlement proofs belonged to the replaced
    /// database and may have sent the requests, so each stays charged in full by the time of its reservation. Only the
    /// schema owner may settle without a proof.
    static func settleOpenReservations(on transaction: any Database) async throws -> Int {
        guard transaction.inTransaction, let sql = transaction as? any SQLDatabase else { throw Failure.unavailable }
        let instant = try InferenceConnectionCheckSchema.clock(on: sql)
        var settled = 0
        for (table, outcome) in [("hosted_authoring_attempts", "outcome"), ("inference_connection_check_attempts", "result")] {
            settled += try await sql.raw("""
                UPDATE \(ident: table) SET settled_at = \(instant), \(ident: outcome) = 'uncertain' WHERE settled_at IS NULL RETURNING audit_id
                """)
                .all()
                .count
        }
        return settled
    }

    private static func writeSettlement(
        _ reservation: Reservation,
        outcome: String,
        tokens: (input: Int64?, output: Int64?),
        digest: SQLQueryString,
        on sql: any SQLDatabase
    ) async throws {
        let instant = try InferenceConnectionCheckSchema.clock(on: sql)
        let (input, output) = tokens
        let row = try await sql.raw("""
            UPDATE hosted_authoring_attempts
            SET settlement_digest = \(digest), settled_at = \(instant), outcome = \(bind: outcome),
                measured_input = \(bind: input), measured_output = \(bind: output)
            WHERE audit_id = \(bind: reservation.auditID) AND settled_at IS NULL
            RETURNING audit_id
            """)
            .first()
        if row != nil {
            return
        }
        // A lost settlement response can replay the same receipt. Different evidence cannot rewrite it.
        let existing = try await sql.raw("""
            SELECT audit_id FROM hosted_authoring_attempts
            WHERE audit_id = \(bind: reservation.auditID) AND settlement_digest = \(bind: reservation.proof.digest) AND settled_at IS NOT NULL AND outcome = \(bind: outcome)
                AND measured_input IS NOT DISTINCT FROM \(bind: input) AND measured_output IS NOT DISTINCT FROM \(bind: output)
            """)
            .first()
        guard existing != nil else { throw Failure.unavailable }
    }
}


extension HostedAuthoringUsage {
    /// Called under the authoring job lock, before the next disclosure intent is inserted.
    static func remainingBudget(
        _ budget: HostedAuthoringInference.Budget,
        binding: StudyService.HostedAuthoringBinding,
        credential: InferenceConnectionService.ApprovedCredential,
        correctionsNeeded: Int,
        on transaction: any Database
    ) async throws -> HostedAuthoringInference.Budget {
        guard transaction.inTransaction, let sql = transaction as? any SQLDatabase else { throw Failure.unavailable }
        let rows = try await sql.raw("""
            SELECT previous_review_digest, outcome, measured_input, measured_output, route_id, route_generation
            FROM hosted_authoring_attempts
            WHERE job_id = \(bind: binding.target.jobID) AND (outcome IS NULL OR outcome <> 'not_sent') LIMIT 5
            """)
            .all()
        guard max(1, correctionsNeeded) <= 5 - rows.count else { throw Failure.exhausted }
        let alreadyStarted = try rows.contains {
            try $0.decode(column: "previous_review_digest", as: String?.self) == binding.previousReviewSHA256
        }
        guard correctionsNeeded > 0 || !alreadyStarted else { throw Failure.unavailable }
        var input = budget.inputTokens
        var output = budget.outputTokens
        var priorInput: Int?
        for row in rows {
            guard try row.decode(column: "outcome", as: String?.self) == "measured",
                  try row.decode(column: "route_id", as: String.self) == credential.routeID,
                  try row.decode(column: "route_generation", as: Int.self) == credential.routeGeneration else {
                throw Failure.unavailable
            }
            let spentInput = try row.decode(column: "measured_input", as: Int.self)
            let spentOutput = try row.decode(column: "measured_output", as: Int.self)
            priorInput = max(priorInput ?? 0, spentInput)
            guard spentInput < input, spentOutput < output else { throw Failure.exhausted }
            input -= spentInput
            output -= spentOutput
        }
        return .init(
            inputBytes: budget.inputBytes, outputBytes: budget.outputBytes, inputTokens: input, outputTokens: output, priorInput: priorInput
        )
    }
}
