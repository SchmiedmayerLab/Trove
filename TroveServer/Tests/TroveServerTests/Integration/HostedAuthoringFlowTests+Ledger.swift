// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import PostgresNIO
import SQLKit
import Testing
@testable import TroveServer


extension HostedAuthoringFlowTests {
    private struct LedgerDigests: Sendable {
        let passages: String
        let questionnaire: String
        let previousReview: String?
    }

    /// Only the uncertain hosted attempt carries into a synthetic day that starts within the hour after its reservation.
    /// It costs the 160 observed input tokens and the eight reserved output tokens of the limits 388 and 10000.
    private static func verifyUncertainCarry(of attempt: UUID, on sql: any SQLDatabase) async throws {
        let stored = try await sql.raw("SELECT reserved_at FROM hosted_authoring_attempts WHERE audit_id = \(bind: attempt)").first()
        let reservedAt = try #require(stored).decode(column: "reserved_at", as: Int64.self)
        for (delay, input, output, fits) in [
            (3600, 228, 9992, true), (3600, 229, 1, false), (3600, 1, 9993, false), (3601, 388, 10_000, true)
        ] {
            let capacity = InferenceLedgerSchema.hasCapacity(
                allowance: "'fixture'", day: "\(literal: Int(reservedAt) + delay)", input: "\(literal: input)", output: "\(literal: output)"
            )
            let row = try #require(try await sql.raw("SELECT \(capacity) AS fits").first())
            #expect(try row.decode(column: "fits", as: Bool.self) == fits)
        }
    }

    /// Exercise the database write boundary using grants available to the runtime.
    static func verifyLedger( // swiftlint:disable:this function_body_length
        job: UUID, revision: UUID, evidence: String, database: any Database
    ) async throws {
        let sql = try #require(database as? any SQLDatabase)
        let attempts = try await sql
            .raw("""
                SELECT audit_id, outcome, measured_input, measured_output, passages_digest, questionnaire_digest, previous_review_digest
                FROM hosted_authoring_attempts WHERE job_id = \(bind: job)
                """)
            .all()
        try #require(attempts.count == 1)
        let dispatched = attempts[0]
        #expect(try dispatched.decode(column: "outcome", as: String.self) == "measured")
        #expect(try dispatched.decode(column: "measured_input", as: Int.self) == 100)
        #expect(try dispatched.decode(column: "measured_output", as: Int.self) == 300)
        #expect(try dispatched.decode(column: "previous_review_digest", as: String?.self) == nil)
        let reviewedJob = try #require(try await AuthoringJobRecord.find(job, on: database))
        let current = try LedgerDigests(
            passages: dispatched.decode(column: "passages_digest", as: String.self),
            questionnaire: dispatched.decode(column: "questionnaire_digest", as: String.self),
            previousReview: #require(reviewedJob.reviewSHA256)
        )
        let origin = try dispatched.decode(column: "audit_id", as: UUID.self)
        let clock = try InferenceConnectionCheckSchema.clock(on: sql)
        let request = UUID()
        let audit = UUID()
        let proof = LedgerSettlementProof()
        let dispatch = InferenceLedgerSchema.disclosureBinding(
            attempt: SQLIdentifier("dispatch"), revision: "\(bind: revision)"
        )
        func copyIntent(_ id: UUID, logicalRequest: UUID, digests: LedgerDigests? = nil, targetJob: UUID? = nil) async throws {
            let digests = digests ?? current
            try await sql
                .raw("""
                    INSERT INTO audit_events (id, occurred_at, actor_issuer, actor_subject, executing_client_id,
                        action, scope_kind, study_id, group_id, target_id, target_version, inference_dispatch, outcome, correlation_id)
                    SELECT \(bind: id), occurred_at, actor_issuer, actor_subject, executing_client_id,
                        action, scope_kind, study_id, group_id, \(bind: targetJob ?? job), target_version, \(dispatch), outcome, correlation_id
                    FROM audit_events CROSS JOIN (
                        SELECT CAST(\(bind: logicalRequest) AS TEXT) AS request_id, component_id, source_digest,
                            CAST(\(bind: digests.passages) AS TEXT) AS passages_digest,
                            CAST(\(bind: digests.questionnaire) AS TEXT) AS questionnaire_digest,
                            CAST(\(bind: digests.previousReview) AS TEXT) AS previous_review_digest, approval_id, credential_id, platform_version_id,
                            128 AS reserved_input, 8 AS reserved_output, CAST(\(bind: proof.digest) AS TEXT) AS settlement_digest
                        FROM hosted_authoring_attempts WHERE audit_id = \(bind: origin)
                    ) dispatch WHERE id = \(bind: origin)
                    """)
                .run()
        }
        @Sendable
        func admit(
            _ id: UUID,
            requestValue: SQLQueryString,
            allowance: String = "fixture",
            digests: LedgerDigests? = nil,
            on writer: (any SQLDatabase)? = nil
        ) async throws {
            let digests = digests ?? current
            try await (writer ?? sql)
                .raw("""
                    INSERT INTO hosted_authoring_attempts (audit_id, job_id, request_id, component_id, source_digest,
                        passages_digest, questionnaire_digest, previous_review_digest, approval_id, credential_id, route_id,
                        route_generation, allowance_id, reserved_at, reserved_input, reserved_output, settlement_digest)
                    SELECT \(bind: id), intent.target_id, \(requestValue), component_id, source_digest, \(bind: digests.passages),
                        \(bind: digests.questionnaire), \(bind: digests.previousReview), approval_id, credential_id, route_id,
                        route_generation, \(bind: allowance),
                        \(clock), 128, 8, \(bind: proof.digest)
                    FROM hosted_authoring_attempts CROSS JOIN audit_events intent
                    WHERE audit_id = \(bind: origin) AND intent.id = \(bind: id)
                    """)
                .run()
        }
        let mismatch = String(repeating: "0", count: 64)
        let wrongPassages = LedgerDigests(passages: mismatch, questionnaire: current.questionnaire, previousReview: current.previousReview)
        try await copyIntent(audit, logicalRequest: request)
        await #expect(throws: (any Error).self) { try await admit(audit, requestValue: "\(bind: UUID())") }
        await #expect(throws: (any Error).self) {
            try await admit(audit, requestValue: "\(bind: request)", digests: wrongPassages)
        }

        // The intent and reservation agree in these cases. Admission still requires the current job inputs.
        let stale = LedgerDigests(passages: current.passages, questionnaire: current.questionnaire, previousReview: nil)
        let wrongQuestionnaire = LedgerDigests(
            passages: current.passages, questionnaire: mismatch, previousReview: current.previousReview
        )
        let wrongReview = LedgerDigests(passages: current.passages, questionnaire: current.questionnaire, previousReview: mismatch)
        let invalidDigests = sql.dialect.name == "postgresql" ? [stale, wrongPassages, wrongQuestionnaire, wrongReview] : [stale]
        for digests in invalidDigests {
            let staleAudit = UUID()
            let staleRequest = UUID()
            try await copyIntent(staleAudit, logicalRequest: staleRequest, digests: digests)
            await #expect(throws: (any Error).self) {
                try await admit(staleAudit, requestValue: "\(bind: staleRequest)", digests: digests)
            }
        }
        try await sql.raw("INSERT INTO hosted_authoring_allowance_limits VALUES ('wrong', 1000, 1000)").run()
        await #expect(throws: (any Error).self) { try await admit(audit, requestValue: "\(bind: request)", allowance: "wrong") }

        if sql.dialect.name == "postgresql" {
            // Insert the mismatch with the initial job row because source bytes and digest are immutable.
            let inconsistentJob = UUID()
            let inconsistentAudit = UUID()
            let inconsistentRequest = UUID()
            let source = Data("Synthetic source with a different digest".utf8)
            try #require(FHIRValidationClient.digest(source) != reviewedJob.digest)
            let creation = try await sql.raw("""
                WITH fixture_job AS (
                    INSERT INTO authoring_jobs (id, study_id, owner_key, request_id, base_revision, format, source_digest,
                        source_bytes, work_until, status, passages, candidate, applied_revision, attempt, lease_until)
                    SELECT \(bind: inconsistentJob), study_id, owner_key, \(bind: UUID()), base_revision, format, source_digest,
                        \(bind: source), work_until, status, passages, candidate, applied_revision, attempt, lease_until
                    FROM authoring_jobs WHERE id = \(bind: job)
                    RETURNING id
                )
                INSERT INTO audit_events (id, occurred_at, actor_issuer, actor_subject, executing_client_id,
                    action, scope_kind, study_id, group_id, target_id, target_version, outcome, correlation_id)
                SELECT \(bind: UUID()), occurred_at, actor_issuer, actor_subject, executing_client_id,
                    action, scope_kind, study_id, group_id, fixture_job.id, target_version, outcome, correlation_id
                FROM audit_events CROSS JOIN fixture_job
                WHERE target_id = \(bind: job) AND action = 'authoring.job.created' AND outcome = 'succeeded'
                RETURNING id
                """)
                .all()
            try #require(creation.count == 1)
            try await copyIntent(inconsistentAudit, logicalRequest: inconsistentRequest, targetJob: inconsistentJob)
            await #expect {
                try await admit(inconsistentAudit, requestValue: "\(bind: inconsistentRequest)")
            } throws: {
                let info = ($0 as? PSQLError)?.serverInfo
                return info?[.sqlState] == "23514" && info?[.message] == "Invalid hosted disclosure intent"
            }
            let admitted = try await sql.raw("SELECT 1 FROM hosted_authoring_attempts WHERE audit_id = \(bind: inconsistentAudit)").first()
            #expect(admitted == nil)
        }

        try await sql.raw("UPDATE hosted_authoring_allowance_limits SET daily_input = 227 WHERE id = 'fixture'").run()
        try await InferenceConnectionCheckDispatchTests.verifyHostedChargeOnAnotherRoute(database: database)
        // The completed hosted call charged 100 input tokens. Exactly one 128-token dispatch fits.
        try await sql.raw("UPDATE hosted_authoring_allowance_limits SET daily_input = 228 WHERE id = 'fixture'").run()
        let checkID = UUID()
        let checkProof = LedgerSettlementProof()
        let storedCredential = try await sql
            .raw("""
                SELECT credential_id FROM hosted_authoring_attempts WHERE audit_id = \(bind: origin)
                """)
            .first()
        let credentialRow = try #require(storedCredential)
        let checkBinding = try InferenceConnectionCheckSchema.auditBinding(
            credential: credentialRow.decode(column: "credential_id", as: UUID.self),
            route: .init(id: routeID, generation: 1, revision: routeRevision, evidenceSHA256: evidence, allowanceID: "fixture"),
            proof: checkProof
        )
        try await sql
            .raw("""
                INSERT INTO audit_events (id, occurred_at, actor_issuer, actor_subject, action, scope_kind, group_id,
                    target_id, target_version, inference_dispatch, outcome, correlation_id)
                SELECT \(bind: checkID), a.occurred_at, a.actor_issuer, a.actor_subject, 'inference.connection.check.intent',
                    'group', a.group_id, v.connection_id, lower(CAST(v.id AS TEXT)), \(bind: checkBinding), 'succeeded', a.correlation_id
                FROM hosted_authoring_attempts h JOIN audit_events a ON a.id = h.audit_id
                    JOIN inference_credential_versions v ON v.id = h.credential_id WHERE h.audit_id = \(bind: origin)
                """)
            .run()
        @Sendable
        func admitCheck(proof: LedgerSettlementProof) async throws {
            try await sql
                .raw("""
                    INSERT INTO inference_connection_check_attempts (audit_id, credential_id, route_id, route_generation,
                        route_revision, evidence_sha256, upstream_allowance_id, reserved_at, reserved_input, reserved_output, settlement_digest)
                    SELECT \(bind: checkID), h.credential_id, h.route_id, h.route_generation, r.route_revision, r.evidence_sha256,
                        h.allowance_id, \(clock), 128, 8, \(bind: proof.digest)
                    FROM hosted_authoring_attempts h JOIN inference_route_registrations r ON r.route_id = h.route_id
                    WHERE h.audit_id = \(bind: origin)
                    """)
                .run()
        }
        if sql.dialect.name == "postgresql" {
            // A concurrent approval change owns this row. Admission must wait or refuse before issuing a permit.
            try await database.transaction { transaction in
                let holder = try #require(transaction as? any SQLDatabase)
                try await holder
                    .raw("""
                        SELECT p.id FROM inference_connection_approvals p JOIN hosted_authoring_attempts h ON h.approval_id = p.id
                        WHERE h.audit_id = \(bind: origin) FOR UPDATE OF p
                        """)
                    .run()
                await #expect(throws: (any Error).self) { try await admit(audit, requestValue: "\(bind: request)") }
            }
            let competing = try await database.transaction { transaction in
                let writer = try #require(transaction as? any SQLDatabase)
                try await admit(audit, requestValue: "\(bind: request)", on: writer)
                let waiting = Task { try await admitCheck(proof: checkProof) }
                try await InferenceConnectionCheckDispatchTests.waitForAllowanceContention(on: writer)
                return waiting
            }
            await #expect(throws: (any Error).self) { try await competing.value }
        } else {
            try await admit(audit, requestValue: "\(bind: request)")
            await #expect(throws: (any Error).self) { try await admitCheck(proof: checkProof) }
        }
        let wrong = HostedAuthoringUsage.Reservation(auditID: audit, proof: .init())
        await #expect(throws: (any Error).self) { try await HostedAuthoringUsage.settle(wrong, as: .notSent, on: database) }
        let owner = HostedAuthoringUsage.Reservation(auditID: audit, proof: proof)
        try await HostedAuthoringUsage.settle(owner, as: .notSent, on: database)
        try await HostedAuthoringUsage.settle(owner, as: .notSent, on: database)
        let retry = UUID()
        try await copyIntent(retry, logicalRequest: request)
        let spelling: SQLQueryString = sql.dialect.name == "sqlite" ? "(SELECT CASE WHEN request_id = lower(request_id) COLLATE BINARY THEN upper(request_id) ELSE lower(request_id) END FROM hosted_authoring_attempts WHERE audit_id = \(bind: audit))" : "\(bind: request)"
        await #expect(throws: (any Error).self) { try await admit(retry, requestValue: spelling) }
        await #expect(throws: (any Error).self) { try await admitCheck(proof: .init()) }
        try await admitCheck(proof: checkProof)
        try await checkProof.withSettlement(on: database) { sql, digest in
            try await sql
                .raw("""
                    UPDATE inference_connection_check_attempts SET settlement_digest = \(digest), settled_at = \(clock),
                        measured_input = 160, measured_output = 2, result = 'failed' WHERE audit_id = \(bind: checkID)
                    """)
                .run()
        }
        let nextRequest = UUID()
        let nextAudit = UUID()
        try await copyIntent(nextAudit, logicalRequest: nextRequest)
        try await sql.raw("UPDATE hosted_authoring_allowance_limits SET daily_input = 356 WHERE id = 'fixture'").run()
        // With a fixed check charge this admission would fit exactly (100 + 128 + 128).
        await #expect(throws: (any Error).self) { try await admit(nextAudit, requestValue: "\(bind: nextRequest)") }
        try await sql.raw("UPDATE hosted_authoring_allowance_limits SET daily_input = 388 WHERE id = 'fixture'").run()
        try await admit(nextAudit, requestValue: "\(bind: nextRequest)")
        let lowerBound = HostedAuthoringUsage.Reservation(auditID: nextAudit, proof: proof)
        try await HostedAuthoringUsage.settle(lowerBound, as: .uncertainOverrun(input: 160, output: nil), on: database)
        try await Self.verifyUncertainCarry(of: nextAudit, on: sql)
    }
}
