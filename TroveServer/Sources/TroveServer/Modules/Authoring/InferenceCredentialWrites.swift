// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit


/// Persists a credential write before any request to the managed store.
/// The caller supplies the live-authorized group and the registered route.
struct InferenceCredentialWrites: Sendable {
    typealias Authorization = @Sendable (any Database, UUID) async throws -> AuditEvent.Context

    enum Failure: Error, Equatable {
        case unavailable
    }

    enum UnconfirmedState: String {
        case notSent = "not-sent"
        case uncertain
    }

    private enum Resolution {
        case active(auditID: UUID)
        case orphan

        var state: String {
            switch self {
            case .active: "active"
            case .orphan: "orphan"
            }
        }

        var auditID: UUID? {
            switch self {
            case let .active(auditID): auditID
            case .orphan: nil
            }
        }
    }

    struct Reservation: Sendable {
        let context: ManagedInferenceCredentialStore.Context
        let resource: String
        let ownedARN: String?
    }

    private struct Ownership: Decodable {
        enum CodingKeys: String, CodingKey {
            case resource = "secret_resource"
            case arn = "aws_secret_arn"
        }

        let resource: String
        let arn: String?
    }

    let database: any Database

    private static func resolve(
        _ confirmed: ManagedInferenceCredentialStore.ConfirmedWrite, resolution: Resolution, on sql: any SQLDatabase
    ) async throws -> Bool {
        let reservation = confirmed.reservation
        guard confirmed.reference.isValid(for: reservation) else { throw Failure.unavailable }
        let row = try await sql.raw("""
            UPDATE inference_credential_versions
            SET state = \(bind: resolution.state), activation_audit_id = \(bind: resolution.auditID)
            WHERE id = \(bind: reservation.context.credentialRevision)
                AND connection_id = \(bind: reservation.context.connectionID)
                AND secret_resource = \(bind: reservation.resource)
                AND secret_version IS NOT DISTINCT FROM \(bind: confirmed.reference.version)
                AND aws_secret_version IS NOT DISTINCT FROM \(bind: confirmed.reference.awsReceipt?.version)
                AND aws_secret_arn IS NOT DISTINCT FROM \(bind: confirmed.reference.awsReceipt?.arn)
                AND COALESCE(last_four, '') = COALESCE(\(bind: confirmed.lastFour), '')
                AND (state = 'confirmed' OR (\(bind: resolution.auditID == nil) AND state = 'orphan'))
            RETURNING id
            """)
            .first()
        return row != nil
    }

    private static func lockEnabledConnection(
        _ context: ManagedInferenceCredentialStore.Context, routeID: String, on sql: any SQLDatabase
    ) async throws -> Bool {
        // PostgreSQL takes a row lock. The same-value write claims SQLite's writer slot before the authorization read.
        let locked = try await sql.raw("""
            UPDATE inference_connections SET disabled_at = disabled_at
            WHERE id = \(bind: context.connectionID) AND group_id = \(bind: context.groupID)
                AND route_id = \(bind: routeID) AND disabled_at IS NULL AND platform_assignment_id IS NULL
                AND credential_selection_audit_id IS NOT DISTINCT FROM \(bind: context.selectionID)
            RETURNING id
            """)
            .first()
        return locked != nil
    }

    /// Called with the connection locked. Only previously confirmed custody can authorize a put.
    private static func ownedARN(
        for context: ManagedInferenceCredentialStore.Context,
        aws: AWSTeamCredentialVault?,
        on sql: any SQLDatabase
    ) async throws -> String? {
        let connection = context.connectionID
        guard let aws else {
            let previous = try await sql.raw("""
                SELECT id FROM inference_credential_versions
                WHERE connection_id = \(bind: connection) AND state <> 'not-sent'
                    AND secret_resource LIKE 'aws-secrets-manager/%'
                LIMIT 1
                """)
                .first()
            guard previous == nil else { throw Failure.unavailable }
            return nil
        }
        let history = try await sql.raw("""
            SELECT DISTINCT secret_resource, aws_secret_arn FROM inference_credential_versions
            WHERE connection_id = \(bind: connection) AND id <> \(bind: context.credentialRevision)
                AND state IN ('confirmed', 'active', 'retired', 'orphan')
            LIMIT 2
            """)
            .all(decoding: Ownership.self)
        if history.isEmpty {
            return nil
        }
        guard history.count == 1, let previous = history.first, let arn = previous.arn,
              previous.resource.utf8.elementsEqual(aws.resource.utf8), aws.ownsARN(arn) else { throw Failure.unavailable }
        return arn
    }

    static func recordConfirmation(
        _ confirmed: ManagedInferenceCredentialStore.ConfirmedWrite, recovering: Bool, on sql: any SQLDatabase
    ) async throws {
        let reservation = confirmed.reservation
        guard confirmed.reference.isValid(for: reservation) else { throw Failure.unavailable }
        let updated = try await sql.raw("""
            UPDATE inference_credential_versions
            SET state = 'confirmed', secret_version = \(bind: confirmed.reference.version), last_four = \(bind: confirmed.lastFour),
                aws_secret_version = \(bind: confirmed.reference.awsReceipt?.version), aws_secret_arn = \(bind: confirmed.reference.awsReceipt?.arn)
            WHERE id = \(bind: reservation.context.credentialRevision)
                AND connection_id = \(bind: reservation.context.connectionID)
                AND secret_resource = \(bind: reservation.resource)
                AND aws_secret_arn IS NOT DISTINCT FROM \(bind: reservation.ownedARN)
                AND (state = 'dispatching' OR (\(bind: recovering) AND state IN ('uncertain', 'confirmed')))
            RETURNING id
            """)
            .first()
        guard updated != nil else { throw Failure.unavailable }
    }
}


extension InferenceCredentialWrites {
    /// The caller may send only after this reservation commits. Concurrent writes and repeated IDs return unavailable.
    func reserve(
        _ reservation: Reservation, registeredRouteID: String, aws: AWSTeamCredentialVault?, authorize: @escaping Authorization
    ) async throws {
        let context = reservation.context
        guard !database.inTransaction else { throw Failure.unavailable }
        try await database.transaction { transaction in
            try await TeamRows.useReadCommitted(on: transaction)
            guard let sql = transaction as? any SQLDatabase else { throw Failure.unavailable }
            let locked = try await Self.lockEnabledConnection(context, routeID: registeredRouteID, on: sql)
            let actor = try await authorize(transaction, context.groupID)
            guard locked, actor.delegationID == nil else { throw Failure.unavailable }
            let ownedARN = try await Self.ownedARN(for: context, aws: aws, on: sql)
            guard ManagedCredentialVault.Reference.sameARN(ownedARN, reservation.ownedARN) else { throw Failure.unavailable }
            let now = Date()
            let inserted = try await sql.raw("""
                INSERT INTO inference_credential_versions (id, connection_id, secret_resource, aws_secret_arn, state, created_at)
                SELECT \(bind: context.credentialRevision), id, \(bind: reservation.resource), \(bind: ownedARN), 'dispatching', \(bind: now)
                FROM inference_connections
                WHERE id = \(bind: context.connectionID) AND group_id = \(bind: context.groupID)
                    AND route_id = \(bind: registeredRouteID) AND disabled_at IS NULL
                    AND NOT EXISTS (
                        SELECT 1 FROM inference_credential_versions AS previous
                        WHERE previous.id = \(bind: context.credentialRevision)
                            OR (previous.connection_id = inference_connections.id
                                AND previous.state IN ('dispatching', 'uncertain', 'confirmed'))
                    )
                ON CONFLICT DO NOTHING
                RETURNING id
                """)
                .first()
            guard inserted != nil else { throw Failure.unavailable }
        }
    }

    /// Recheck the committed reservation and hold authorization through transport submission.
    func authorizeDispatch(
        _ reservation: Reservation,
        registeredRouteID: String,
        authorize: @escaping Authorization,
        submit: @escaping @Sendable () throws -> Void
    ) async throws {
        guard !database.inTransaction else { throw Failure.unavailable }
        let context = reservation.context
        try await database.transaction { transaction in
            try await TeamRows.useReadCommitted(on: transaction)
            guard let sql = transaction as? any SQLDatabase,
                  try await Self.lockEnabledConnection(context, routeID: registeredRouteID, on: sql) else { throw Failure.unavailable }
            let lock: SQLQueryString = sql.dialect.name == "postgresql" ? " FOR UPDATE" : ""
            let pending = try await sql.raw("""
                SELECT id FROM inference_credential_versions
                WHERE id = \(bind: context.credentialRevision) AND connection_id = \(bind: context.connectionID)
                    AND secret_resource = \(bind: reservation.resource)
                    AND aws_secret_arn IS NOT DISTINCT FROM \(bind: reservation.ownedARN) AND state = 'dispatching'\(lock)
                """)
                .first()
            guard pending != nil else { throw Failure.unavailable }
            let actor = try await authorize(transaction, context.groupID)
            guard actor.delegationID == nil else { throw Failure.unavailable }
            try submit()
        }
    }

    /// Only a write that never entered transport submission can release its connection fence.
    func recordUnconfirmed(_ state: UnconfirmedState, for reservation: Reservation) async throws {
        guard !database.inTransaction else { throw Failure.unavailable }
        try await database.transaction { transaction in
            try await TeamRows.useReadCommitted(on: transaction)
            guard let sql = transaction as? any SQLDatabase else { throw Failure.unavailable }
            let updated = try await sql.raw("""
                UPDATE inference_credential_versions
                SET state = \(bind: state.rawValue)
                WHERE id = \(bind: reservation.context.credentialRevision)
                    AND connection_id = \(bind: reservation.context.connectionID)
                    AND secret_resource = \(bind: reservation.resource)
                    AND aws_secret_arn IS NOT DISTINCT FROM \(bind: reservation.ownedARN)
                    AND state IN ('dispatching', \(bind: state.rawValue))
                RETURNING id
                """)
                .first()
            guard updated != nil else { throw Failure.unavailable }
        }
    }

    func recordConfirmation(_ confirmed: ManagedInferenceCredentialStore.ConfirmedWrite) async throws {
        guard !database.inTransaction else { throw Failure.unavailable }
        try await database.transaction { transaction in
            try await TeamRows.useReadCommitted(on: transaction)
            guard let sql = transaction as? any SQLDatabase else { throw Failure.unavailable }
            try await Self.recordConfirmation(confirmed, recovering: false, on: sql)
        }
    }

    /// Reauthorize immediately before publishing the confirmed version, and commit its audit with the rotation.
    func activate(
        _ confirmed: ManagedInferenceCredentialStore.ConfirmedWrite, registeredRouteID: String, authorize: @escaping Authorization
    ) async throws {
        try await activate(confirmed, registeredRouteID: registeredRouteID, authorize: authorize) { _ in }
    }

    /// Commits the receipt with activation, so replay cannot report a success that went uncommitted.
    func activate<Success: Sendable>(
        _ confirmed: ManagedInferenceCredentialStore.ConfirmedWrite,
        registeredRouteID: String,
        authorize: @escaping Authorization,
        complete: @escaping @Sendable (any Database) async throws -> Success
    ) async throws -> Success {
        guard !database.inTransaction else { throw Failure.unavailable }
        let context = confirmed.reservation.context
        return try await database.transaction { transaction in
            try await TeamRows.useReadCommitted(on: transaction)
            guard let sql = transaction as? any SQLDatabase else { throw Failure.unavailable }
            let locked = try await Self.lockEnabledConnection(context, routeID: registeredRouteID, on: sql)
            let actor = try await authorize(transaction, context.groupID)
            guard locked, actor.delegationID == nil else { throw Failure.unavailable }
            try await sql.raw("""
                UPDATE inference_credential_versions SET state = 'retired'
                WHERE connection_id = \(bind: context.connectionID) AND state = 'active'
                """)
                .run()
            let receipt = try await AuditRepository.recordMutation(.init(
                context: actor,
                action: .inferenceCredentialActivated,
                scope: .group(groupID: context.groupID),
                target: .init(id: context.connectionID, version: context.credentialRevision.uuidString.lowercased())
            ), on: transaction)
            guard try await Self.resolve(confirmed, resolution: .active(auditID: receipt.id), on: sql) else {
                throw Failure.unavailable
            }
            return try await complete(transaction)
        }
    }

    /// Keeps an exact remotely confirmed reference available for reconciliation after a refused activation.
    /// A committed activation whose response was lost will never be rolled back by this operation.
    func recordOrphan(_ confirmed: ManagedInferenceCredentialStore.ConfirmedWrite) async throws {
        guard !database.inTransaction else { throw Failure.unavailable }
        try await database.transaction { transaction in
            try await TeamRows.useReadCommitted(on: transaction)
            guard let sql = transaction as? any SQLDatabase,
                  try await Self.resolve(confirmed, resolution: .orphan, on: sql) else { throw Failure.unavailable }
        }
    }
}


extension InferenceCredentialWrites {
    enum AWSPlan: Sendable {
        case add(ownedARN: String?)
        case recover(AWSTeamCredentialVault.Receipt)
    }

    /// Only a different confirmed revision can establish custody for recovery of this command.
    private static func awsPlan(
        _ context: ManagedInferenceCredentialStore.Context, aws: AWSTeamCredentialVault, on sql: any SQLDatabase
    ) async throws -> AWSPlan {
        let arn = try await Self.ownedARN(for: context, aws: aws, on: sql)
        let occupied = try await sql.raw("""
            SELECT id, connection_id, state, secret_resource, aws_secret_arn FROM inference_credential_versions
            WHERE id = \(bind: context.credentialRevision)
                OR (connection_id = \(bind: context.connectionID) AND state IN ('dispatching', 'uncertain', 'confirmed'))
            LIMIT 2
            """)
            .all()
        guard !occupied.isEmpty else {
            return .add(ownedARN: arn)
        }
        guard occupied.count == 1, let row = occupied.first, let arn,
              try row.decode(column: "id", as: UUID.self) == context.credentialRevision,
              try row.decode(column: "connection_id", as: UUID.self) == context.connectionID,
              try ["dispatching", "uncertain", "confirmed"].contains(row.decode(column: "state", as: String.self)),
              try row.decode(column: "secret_resource", as: String.self).utf8.elementsEqual(aws.resource.utf8),
              try ManagedCredentialVault.Reference.sameARN(row.decode(column: "aws_secret_arn", as: String?.self), arn) else {
            throw Failure.unavailable
        }
        return .recover(.init(arn: arn, version: context.credentialRevision.uuidString.lowercased()))
    }

    func withAWSPlan<Result: Sendable>(
        _ context: ManagedInferenceCredentialStore.Context,
        routeID: String,
        aws: AWSTeamCredentialVault,
        authorize: @escaping Authorization,
        perform: @escaping @Sendable (AWSPlan, any SQLDatabase) async throws -> Result
    ) async throws -> Result {
        guard !database.inTransaction else { throw Failure.unavailable }
        return try await database.transaction { transaction in
            try await TeamRows.useReadCommitted(on: transaction)
            guard let sql = transaction as? any SQLDatabase,
                  try await Self.lockEnabledConnection(context, routeID: routeID, on: sql) else { throw Failure.unavailable }
            let plan = try await Self.awsPlan(context, aws: aws, on: sql)
            let actor = try await authorize(transaction, context.groupID)
            guard actor.delegationID == nil else { throw Failure.unavailable }
            return try await perform(plan, sql)
        }
    }
}
