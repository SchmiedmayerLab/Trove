// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit


extension RecoverySourceRetirement {
    enum Target: Sendable {
        case source(UUID)
        case installation(UUID)
    }

    struct State: Sendable {
        let source: SourceBinding
        let installation: SourceInstallation?

        var scope: RecoveryScopeID {
            if let installation {
                return .installation(participant: source.participantID, source: source.id, registration: installation.registrationID)
            }
            return .source(participant: source.participantID, source: source.id)
        }

        var revoked: Bool {
            if let installation {
                return installation.revokedAt != nil
            }
            return source.revokedAt != nil
        }

        func requireLinkage() throws {
            guard source.kind == .participantApp,
                  installation.map({ $0.participantID == source.participantID && $0.sourceID == source.id }) ?? true else {
                throw RecoveryGateError.mismatch
            }
        }
    }

    static func sql(_ database: any Database) throws -> any SQLDatabase {
        guard let sql = database as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
        return sql
    }

    static func load(_ target: Target, participant: UUID, on database: any Database) async throws -> State {
        let sql = try sql(database)
        let sourceID: UUID
        let installation: SourceInstallation?
        switch target {
        case .source(let id):
            sourceID = id
            installation = nil
        case .installation(let id):
            guard let row = try await sql.raw("""
                SELECT * FROM source_installations WHERE participant_id = \(bind: participant) AND registration_id = \(bind: id)
                """)
                .first() else { throw ServerError.notFound("Source installation not found") }
            let retained = try SourceInstallation(row: row)
            guard retained.participantID == participant, retained.registrationID == id else { throw RecoveryGateError.mismatch }
            installation = retained
            sourceID = retained.sourceID
        }
        guard let row = try await sql.raw("SELECT * FROM source_bindings WHERE id = \(bind: sourceID) AND participant_id = \(bind: participant)")
            .first() else { throw ServerError.notFound("Source binding not found") }
        let source = try SourceBinding(row: row)
        guard source.kind == .participantApp else { throw ServerError.notFound("Native source binding not found") }
        guard source.id == sourceID, source.participantID == participant,
              installation.map({ $0.sourceID == source.id && $0.participantID == source.participantID }) ?? true else {
            throw RecoveryGateError.mismatch
        }
        let state = State(source: source, installation: installation)
        try state.requireLinkage()
        return state
    }

    static func lock(_ target: Target, context: AuthContext, on transaction: any Database) async throws -> State {
        let participant = try await SourceBindingService.lockParticipant(context, on: transaction)
        let state = try await load(target, participant: participant, on: transaction)
        let sql = try sql(transaction)
        if sql.dialect.name != "sqlite" {
            guard try await sql.raw("SELECT id FROM source_bindings WHERE id = \(bind: state.source.id) FOR UPDATE").all().count == 1 else {
                throw RecoveryGateError.missingTarget
            }
        }
        return try await load(target, participant: participant, on: transaction)
    }

    static func micros(_ column: String, on sql: any SQLDatabase) -> SQLQueryString {
        if sql.dialect.name == "sqlite" {
            return "CAST(round(\(ident: column) * 1000000) AS BIGINT)"
        }
        return "(extract(epoch FROM \(ident: column)) * 1000000)::bigint"
    }

    static func time(_ state: State, revoked: Bool, on transaction: any Database) async throws -> Int64 {
        let sql = try sql(transaction)
        let column = revoked ? "revoked_at" : "created_at"
        let row: (any SQLRow)?
        if let installation = state.installation {
            row = try await sql.raw("""
                SELECT \(micros(column, on: sql)) AS micros FROM source_installations
                WHERE participant_id = \(bind: installation.participantID) AND registration_id = \(bind: installation.registrationID)
                AND source_id = \(bind: installation.sourceID) AND \(ident: column) IS NOT NULL
                """)
                .first()
        } else {
            row = try await sql.raw("""
                SELECT \(micros(column, on: sql)) AS micros FROM source_bindings
                WHERE id = \(bind: state.source.id) AND participant_id = \(bind: state.source.participantID) AND \(ident: column) IS NOT NULL
                """)
                .first()
        }
        guard let row else { throw RecoveryGateError.mismatch }
        return try row.decode(column: "micros", as: Int64.self)
    }

    static func capture(_ state: State, principal: UUID?, on transaction: any Database) async throws -> Self {
        try state.requireLinkage()
        let source = state.source
        let sourceTime = try await time(.init(source: source, installation: nil), revoked: false, on: transaction)
        var installation: Installation?
        if let native = state.installation {
            let created = try await time(state, revoked: false, on: transaction)
            installation = .init(registrationID: native.registrationID, createdAtMicroseconds: created)
        }
        let request = Self(
            participantID: source.participantID,
            principalID: principal,
            sourceID: source.id,
            repositoryKind: source.repositoryKind,
            keyID: source.keyID,
            keyEpoch: source.keyEpoch.rawValue,
            sourceCreatedAtMicroseconds: sourceTime,
            installation: installation
        )
        try request.validate(journal: principal != nil)
        return request
    }

    func verifyNativeCreation(actor: AuditActor, on transaction: any Database) async throws {
        try await verifyCreation(registration: nil, retained: true, owner: actor, on: transaction)
        if let installation {
            try await verifyCreation(registration: installation.registrationID, retained: true, owner: actor, on: transaction)
        }
    }

    func matchesSource(_ source: SourceBinding, on transaction: any Database) async throws -> Bool {
        let actual = try await Self.capture(.init(source: source, installation: nil), principal: principalID, on: transaction)
        return actual.participantID == participantID && actual.sourceID == sourceID && actual.repositoryKind == repositoryKind
            && actual.keyID == keyID && actual.keyEpoch == keyEpoch && actual.sourceCreatedAtMicroseconds == sourceCreatedAtMicroseconds
    }

    func apply(_ state: State, context: AuditEvent.Context, on transaction: any Database) async throws -> RecoverySourceRetirementEffect {
        guard !state.revoked, try await Self.capture(state, principal: principalID, on: transaction) == self else {
            throw RecoveryGateError.mismatch
        }
        let sql = try Self.sql(transaction)
        let date = max(Date(), state.installation?.createdAt ?? state.source.createdAt)
        if let installation {
            try await sql.raw("""
                UPDATE source_installations SET revoked_at = \(bind: date)
                WHERE participant_id = \(bind: participantID) AND source_id = \(bind: sourceID)
                    AND registration_id = \(bind: installation.registrationID) AND revoked_at IS NULL
                """)
                .run()
        } else {
            try await sql.raw("""
                UPDATE source_bindings SET revoked_at = \(bind: date)
                WHERE id = \(bind: sourceID) AND participant_id = \(bind: participantID) AND revoked_at IS NULL
                """)
                .run()
        }
        let effective = try await Self.time(state, revoked: true, on: transaction)
        let audit = try await AuditRepository.recordMutation(event(context: context, effective: effective), on: transaction)
        return .init(effectiveAtMicroseconds: effective, auditID: audit.id)
    }

    func verifyAudit(
        effective: Int64, actor: AuditActor, on transaction: any Database, auditID: UUID? = nil
    ) async throws {
        let sql = try Self.sql(transaction)
        let binding: SQLQueryString = auditID.map { "AND id = \(bind: $0)" } ?? ""
        guard try await sql.raw("""
            SELECT id FROM audit_events
            WHERE action = \(bind: action.rawValue) AND scope_kind = 'participant_source' AND participant_id = \(bind: participantID)
                AND source_binding_id = \(bind: sourceID) AND target_id = \(bind: targetID)
                AND target_version = \(bind: version(effective)) AND outcome = 'succeeded' \(binding)
                AND ((actor_issuer = \(bind: RedactedSQLBind(value: actor.issuer)) AND actor_subject = \(bind: RedactedSQLBind(value: actor.subject)))
                    OR (\(bind: auditID == nil) AND actor_issuer = 'urn:trove:recovery' AND actor_subject = 'source-replay'))
            """)
            .all().count == 1 else { throw RecoveryGateError.mismatch }
    }
}
