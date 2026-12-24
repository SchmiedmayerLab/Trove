// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import FluentPostgresDriver
import FluentSQLiteDriver
import Foundation
import SQLKit


extension InferenceConnectionService {
    private struct CheckIntent: Sendable {
        let auditID: UUID
        let proof: LedgerSettlementProof
        let route: Route
        let admittedRoute: InferenceConnectionCheckSchema.AuditRoute
        let makeSession: Route.CheckSession
        let credential: SelectedCredential
        let selectionID: UUID?
    }

    private static func lockCheckAllowances(
        _ allowanceID: String?, on transaction: any Database, sql: any SQLDatabase
    ) async throws {
        guard let allowanceID else {
            return
        }
        try await InferenceConnectionCheckSchema.lockAllowance(allowanceID, on: sql)
        try await HostedAuthoringUsage.lockAllowance(allowanceID, on: transaction, sql: sql)
    }

    private static func isCheckAllowanceExhaustion(_ error: any Error) -> Bool {
        switch error {
        case let error as PSQLError:
            return error.code == .server && error.serverInfo?[.sqlState] == "23514"
                && error.serverInfo?[.constraintName] == InferenceLedgerSchema.checkCapacityConstraint
        case let error as SQLiteError:
            return (error.reason == .constraint || error.reason == .constraintTriggerFailed)
                && error.message == InferenceLedgerSchema.checkCapacityMessage
        default:
            return false
        }
    }

    private static func insertCheckIntent(_ intent: CheckIntent, on sql: any SQLDatabase) async throws {
        let clock = try InferenceConnectionCheckSchema.clock(on: sql)
        let route = intent.admittedRoute
        let input = InferenceConnectionCheck.inputTokenLimit
        let output = InferenceConnectionCheck.outputTokenLimit
        do {
            try await sql.raw("""
                INSERT INTO inference_connection_check_attempts
                    (audit_id, credential_id, platform_assignment_id, platform_version_id, credential_selection_audit_id,
                        route_id, route_generation, route_revision, evidence_sha256,
                        upstream_allowance_id, reserved_at, reserved_input, reserved_output, settlement_digest)
                VALUES (\(bind: intent.auditID), \(bind: intent.credential.teamVersionID), \(bind: intent.credential.assignmentID),
                    \(bind: intent.credential.platformVersionID), \(bind: intent.selectionID), \(bind: route.id),
                    \(bind: route.generation), \(bind: route.revision), \(bind: route.evidenceSHA256), \(bind: route.allowanceID),
                    \(clock), \(bind: input), \(bind: output), \(bind: intent.proof.digest))
                """)
                .run()
        } catch where isCheckAllowanceExhaustion(error) {
            throw Failure.checkRateLimited
        }
    }

    private static func recordCheckAudit(
        _ actor: AuditEvent.Context,
        target: (groupID: UUID, connectionID: UUID),
        credential: (source: SelectedCredential, selectionID: UUID?),
        binding: (route: InferenceConnectionCheckSchema.AuditRoute, proof: LedgerSettlementProof),
        on transaction: any Database
    ) async throws -> UUID {
        let dispatch = InferenceConnectionCheckSchema.auditBinding(
            credential: credential.source.revision,
            route: binding.route,
            proof: binding.proof,
            selectionID: credential.selectionID,
            assignmentID: credential.source.assignmentID
        )
        return try await AuditRepository.recordInferenceDispatch(
            .init(
                context: actor,
                action: .inferenceConnectionCheckIntent,
                scope: .group(groupID: target.groupID),
                target: .init(id: target.connectionID, version: credential.source.revision.uuidString.lowercased())
            ),
            binding: dispatch,
            on: transaction
        ).id
    }

    private func runCheck(
        _ intent: CheckIntent, groupID: UUID, connectionID: UUID
    ) async -> InferenceConnectionCheck.Evidence {
        guard let actor = AuthContext.current else {
            return .notSent
        }
        let credential = intent.credential
        let authorize: HostedAuthoringDispatchGate.Authorization = { handoff in
            try await AuthContext.$current.withValue(actor) {
                try await self.authorizeCheckDispatch(intent, groupID: groupID, connectionID: connectionID, handoff: handoff)
            }
        }
        let bytes: Data
        do {
            try Task.checkCancellation()
            try await authorize {}
            bytes = try await credential.read(
                route: intent.route, groupID: groupID, connectionID: connectionID, authorize: authorize
            )
            try await authorize {}
        } catch {
            return .notSent
        }
        return await InferenceConnectionCheck {
            try intent.makeSession(bytes, $0, authorize)
        }.run()
    }

    private func authorizeCheckDispatch(
        _ intent: CheckIntent, groupID: UUID, connectionID: UUID, handoff: @escaping HostedAuthoringDispatchGate.Handoff
    ) async throws {
        try Task.checkCancellation()
        let access = try await authorization.prepareInferenceConnectionAccess(.checkConnection, groupID: groupID)
        try await database.transaction { transaction in
            try await TeamRows.useReadCommitted(on: transaction)
            guard let sql = transaction as? any SQLDatabase else { throw Failure.unavailable }
            let connection = try await Self.lockConnection(groupID: groupID, connectionID: connectionID, on: sql)
            try await InferenceRouteRegistration.lock(connection.routeID, on: transaction)
            guard connection.disabledAt == nil, connection.selectionID == intent.selectionID,
                  connection.routeID.utf8.elementsEqual(intent.admittedRoute.id.utf8),
                  try await InferenceRouteRegistration.upstreamAllowanceID(connection.routeID, intent.route, on: sql)
                    == intent.admittedRoute.allowanceID else { throw Failure.unavailable }
            let active = await Result {
                try await Self.requireTeamRoute(
                    connection.routeID, route: intent.route, groupID: groupID, defaultGrant: connection.defaultGrant, on: sql
                )
                return try await Self.activeCredential(
                    connection, target: (groupID, connectionID), route: intent.route, on: transaction, sql: sql
                )
            }
            let current = try await authorization.refreshInferenceConnectionAccess(access)
            _ = try await authorization.authorizeInferenceConnection(current, permission: .checkConnection, groupID: groupID, on: transaction)
            guard try intent.credential.matches(active.get()) else { throw Failure.unavailable }
            try await InferenceConnectionCheckSchema.requireDispatch(intent.auditID, on: sql)
            try await handoff()
        }
    }

    /// The bodyless check uses the route and credential selected by the committed intent.
    func check(groupID: UUID, connectionID: UUID) async throws -> InferenceConnectionCheck.Outcome {
        // An inner transaction may return without committing independently.
        guard !database.inTransaction else { throw Failure.unavailable }
        let access = try await authorizedGroupAccess(.checkConnection, groupID: groupID)
        // reserveCheck sets read committed as the transaction's first statement.
        let intent = try await database.transaction { transaction in
            try await reserveCheck(groupID: groupID, connectionID: connectionID, access: access, on: transaction)
        }
        let evidence = await runCheck(intent, groupID: groupID, connectionID: connectionID)
        switch evidence {
        case .unknown:
            // The attempt stays open. It is charged in full and blocks the allowance's checks for a limited time.
            return .failed
        case let .uncertainOverrun(input, output):
            try await settleCheck(intent, result: "uncertain", input: input, output: output)
            return .failed
        case .notSent:
            // Record the confirmed non-send even if the caller has cancelled.
            try await settleCheck(intent, result: "not_sent", input: 0, output: 0)
            return .failed
        case let .finished(outcome, input, output):
            try await settleCheck(intent, result: outcome.rawValue, input: input, output: output)
            return outcome
        }
    }

    // swiftlint:disable:next function_body_length
    private func reserveCheck(
        groupID: UUID, connectionID: UUID, access: InferenceConnectionAccess, on transaction: any Database
    ) async throws -> CheckIntent {
        guard let sql = transaction as? any SQLDatabase else { throw Failure.unavailable }
        if sql.dialect.name == "postgresql" {
            // The quota read must see commits made by a previous holder of the allowance lock.
            try await sql.raw("SET TRANSACTION ISOLATION LEVEL READ COMMITTED").run()
        }
        // This first write also takes SQLite's database writer lock.
        let connection = try await Self.lockConnection(groupID: groupID, connectionID: connectionID, on: sql)
        try await InferenceRouteRegistration.lock(connection.routeID, on: transaction)
        let route = configuredRoute(connection.routeID, for: groupID)
        let allowanceID: String? = if let route {
            try await InferenceRouteRegistration.upstreamAllowanceID(connection.routeID, route, on: sql)
        } else {
            nil
        }
        let settings = try await InferencePlatformDefault.readIfPresent(on: sql, lockForEligibility: true)
        try await Self.lockCheckAllowances(allowanceID, on: transaction, sql: sql)
        // Recheck after the settings and allowance locks before disclosing either decision.
        let allowanceAccess = try await authorization.refreshInferenceConnectionAccess(access)
        _ = try await authorization.authorizeInferenceConnection(
            allowanceAccess, permission: .checkConnection, groupID: groupID, on: transaction
        )
        guard connection.disabledAt == nil, let route, let makeSession = route.makeCheckSession, let settings else { throw Failure.unavailable }
        try await settings.requireTeamRoute(connection.routeID, route: route, groupID: groupID, defaultGrant: connection.defaultGrant, on: sql)
        guard let allowanceID else { throw Failure.policyChanged }
        guard try await InferenceConnectionCheckSchema.hasCapacity(allowanceID: allowanceID, on: sql) else {
            throw Failure.checkRateLimited
        }
        let selected = await Result {
            try await Self.activeCredential(connection, target: (groupID, connectionID), route: route, on: transaction, sql: sql)
        }
        let current = try await authorization.refreshInferenceConnectionAccess(access)
        let actor = try await authorization.authorizeInferenceConnection(current, permission: .checkConnection, groupID: groupID, on: transaction)
        let credential = try selected.get()
        try Task.checkCancellation()
        let proof = LedgerSettlementProof()
        let auditRoute = InferenceConnectionCheckSchema.AuditRoute(
            id: connection.routeID,
            generation: route.generation,
            revision: route.revision,
            evidenceSHA256: route.evidenceSHA256,
            allowanceID: allowanceID
        )
        let auditID = try await Self.recordCheckAudit(
            actor,
            target: (groupID, connectionID),
            credential: (credential, connection.selectionID),
            binding: (auditRoute, proof),
            on: transaction
        )
        let intent = CheckIntent(
            auditID: auditID,
            proof: proof,
            route: route,
            admittedRoute: auditRoute,
            makeSession: makeSession,
            credential: credential,
            selectionID: connection.selectionID
        )
        // The insert guard uses the stored reservation instant for the daily budget.
        try await Self.insertCheckIntent(intent, on: sql)
        return intent
    }

    private func settleCheck(_ intent: CheckIntent, result: String, input: Int?, output: Int?) async throws {
        // Persist confirmed outcomes even when cancellation ended the provider request.
        try await Task {
            try await persistCheckSettlement(intent, result: result, input: input, output: output)
        }.value
    }

    private func persistCheckSettlement(_ intent: CheckIntent, result: String, input: Int?, output: Int?) async throws {
        try await intent.proof.withSettlement(on: database) { sql, digest in
            let now = try InferenceConnectionCheckSchema.clock(on: sql)
            let route = intent.admittedRoute
            let changed = try await sql.raw("""
                UPDATE inference_connection_check_attempts SET settled_at = \(now), result = \(bind: result),
                    settlement_digest = \(digest), measured_input = \(bind: input), measured_output = \(bind: output)
                WHERE audit_id = \(bind: intent.auditID) AND settled_at IS NULL
                    AND credential_id IS NOT DISTINCT FROM \(bind: intent.credential.teamVersionID)
                    AND platform_assignment_id IS NOT DISTINCT FROM \(bind: intent.credential.assignmentID)
                    AND platform_version_id IS NOT DISTINCT FROM \(bind: intent.credential.platformVersionID)
                    AND credential_selection_audit_id IS NOT DISTINCT FROM \(bind: intent.selectionID)
                    AND route_id = \(bind: route.id) AND route_generation = \(bind: route.generation)
                    AND route_revision = \(bind: route.revision) AND evidence_sha256 = \(bind: route.evidenceSHA256)
                    AND upstream_allowance_id = \(bind: route.allowanceID)
                RETURNING audit_id
                """)
                .first()
            guard changed != nil else { throw Failure.unavailable }
        }
    }
}
