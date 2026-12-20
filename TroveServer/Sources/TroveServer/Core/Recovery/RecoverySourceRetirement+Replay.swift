// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit


extension RecoverySourceRetirement {
    /// Registration IDs are participant-scoped; an independently retained source identity cannot change between restrictions.
    struct History {
        private struct LogicalSource: Hashable {
            let participant: UUID
            let repository: String
        }

        private var sources: [UUID: RecoverySourceRetirement] = [:]
        private var logical: [LogicalSource: UUID] = [:]
        private var keys: [UUID: UUID] = [:]
        private var retired = Set<RecoveryScopeID.LockIdentity>()
        private var sourceRetiredAt: [UUID: Int64] = [:]
        private var latestInstallationBirth: [UUID: Int64] = [:]

        mutating func verify(
            _ result: RecoveryJournalResult, operation: RecoveryRestriction, audits: inout Set<UUID>
        ) throws {
            guard case .sourceRetired(let effect) = result.outcome else {
                return
            }
            guard case .sourceRetirement(let request) = operation,
                  retired.insert(request.scope.lockIdentity).inserted, audits.insert(effect.auditID).inserted else {
                throw RecoveryJournalError.invalidRecord
            }
            if let installation = request.installation {
                guard installation.createdAtMicroseconds <= (sourceRetiredAt[request.sourceID] ?? Int64.max) else {
                    throw RecoveryJournalError.invalidRecord
                }
                latestInstallationBirth[request.sourceID] = max(latestInstallationBirth[request.sourceID] ?? 0, installation.createdAtMicroseconds)
            } else {
                guard effect.effectiveAtMicroseconds >= (latestInstallationBirth[request.sourceID] ?? 0) else {
                    throw RecoveryJournalError.invalidRecord
                }
                sourceRetiredAt[request.sourceID] = effect.effectiveAtMicroseconds
            }
            let identity = LogicalSource(participant: request.participantID, repository: request.repositoryKind.rawValue)
            guard logical.updateValue(request.sourceID, forKey: identity).map({ $0 == request.sourceID }) ?? true,
                  keys.updateValue(request.sourceID, forKey: request.keyID).map({ $0 == request.sourceID }) ?? true else {
                throw RecoveryJournalError.invalidRecord
            }
            if let previous = sources.updateValue(request, forKey: request.sourceID) {
                guard previous.participantID == request.participantID, previous.principalID == request.principalID,
                      previous.repositoryKind == request.repositoryKind, previous.keyID == request.keyID,
                      previous.keyEpoch == request.keyEpoch, previous.sourceCreatedAtMicroseconds == request.sourceCreatedAtMicroseconds else {
                    throw RecoveryJournalError.invalidRecord
                }
            }
        }
    }

    func verifyCreation(
        registration: UUID?, retained: Bool, owner: AuditActor?, on transaction: any Database
    ) async throws {
        let sql = try Self.sql(transaction)
        let action: AuditEvent.Action = registration == nil ? .sourceRegistered : .sourceInstallationRegistered
        let scoped: SQLQueryString = registration.map { registration in
            "target_id = \(bind: registration) AND (participant_id = \(bind: participantID) OR source_binding_id = \(bind: sourceID))"
        } ?? "(target_id = \(bind: sourceID) OR source_binding_id = \(bind: sourceID))"
        let rows = try await sql.raw("""
            SELECT target_id, target_version, participant_id, source_binding_id, actor_issuer, actor_subject, scope_kind, outcome FROM audit_events
            WHERE action = \(bind: action.rawValue) AND (\(scoped)) LIMIT 2
            """)
            .all()
        guard rows.count <= 1 else { throw RecoveryGateError.mismatch }
        guard let row = rows.first else {
            guard !retained else { throw RecoveryGateError.mismatch }
            return
        }
        guard retained, let owner, try row.decode(column: "target_id", as: UUID.self) == (registration ?? sourceID),
              try row.decode(column: "target_version", as: String?.self) == nil,
              try row.decode(column: "participant_id", as: UUID?.self) == participantID,
              try row.decode(column: "source_binding_id", as: UUID?.self) == sourceID,
              try row.decode(column: "scope_kind", as: String.self) == "participant_source",
              try row.decode(column: "outcome", as: String.self) == "succeeded" else { throw RecoveryGateError.mismatch }
        let actor = try AuditActor(
            issuer: row.decode(column: "actor_issuer", as: String.self), subject: row.decode(column: "actor_subject", as: String.self)
        )
        guard actor == owner else { throw RecoveryGateError.mismatch }
    }

    private func replayOwner(
        _ principal: RecoveryMembershipRuntime.PrincipalResolver, on transaction: any Database
    ) async throws -> AuditActor? {
        guard try await Participant.find(participantID, on: transaction) != nil else {
            // A trusted post-checkpoint source restriction can retire an omitted participant's source
            // without recreating an owner. Registration checks the immutable principal marker as well.
            return nil
        }
        let participant = try await ConsentRepository(database: transaction).lockParticipant(id: participantID, on: transaction)
        let actor = AuditActor(issuer: participant.identityProviderIssuer, subject: participant.identityProviderId)
        guard try await principal(actor, transaction) == principalID else { throw RecoveryGateError.mismatch }
        return actor
    }

    private func replaySource(
        owner: AuditActor?, on transaction: any Database
    ) async throws -> SourceBinding? {
        let sql = try Self.sql(transaction)
        if let row = try await sql.raw("SELECT * FROM source_bindings WHERE id = \(bind: sourceID) FOR UPDATE").first() {
            let source = try SourceBinding(row: row)
            guard let owner, source.kind == .participantApp,
                  source.identifierRoot == owner.issuer + "/trove/sources/" + sourceID.uuidString.lowercased(),
                  source.participantIdentifierSystem == owner.issuer + "/trove/participants",
                  source.participantIdentifierValue == participantID.uuidString.lowercased(),
                  try await matchesSource(source, on: transaction) else {
                throw RecoveryGateError.mismatch
            }
            try await verifyCreation(registration: nil, retained: true, owner: owner, on: transaction)
            return source
        }
        // A reused logical source/key is inconsistent with the native one-source-per-repository contract.
        // Never change the competing row or silently redirect the restriction.
        guard try await sql.raw("SELECT id FROM source_bindings WHERE key_id = \(bind: keyID) LIMIT 1").all().isEmpty else {
            throw RecoveryGateError.mismatch
        }
        guard try await sql.raw("""
            SELECT id FROM source_bindings WHERE participant_id = \(bind: participantID)
                AND repository_kind = \(bind: repositoryKind.rawValue) AND kind = 'participant-app' LIMIT 1
            """)
            .all().isEmpty else { throw RecoveryGateError.mismatch }
        try await verifyCreation(registration: nil, retained: false, owner: owner, on: transaction)
        return nil
    }

    private func replayState(
        _ principal: RecoveryMembershipRuntime.PrincipalResolver, on transaction: any Database
    ) async throws -> State? {
        let owner = try await replayOwner(principal, on: transaction)
        let source = try await replaySource(owner: owner, on: transaction)
        guard let installation else {
            return source.map { .init(source: $0, installation: nil) }
        }
        let sql = try Self.sql(transaction)
        if let row = try await sql.raw("""
            SELECT * FROM source_installations
            WHERE participant_id = \(bind: participantID) AND registration_id = \(bind: installation.registrationID) FOR UPDATE
            """)
            .first() {
            guard let source else { throw RecoveryGateError.mismatch }
            let native = try SourceInstallation(row: row)
            guard native.participantID == participantID, native.sourceID == sourceID,
                  native.registrationID == installation.registrationID else { throw RecoveryGateError.mismatch }
            let state = State(source: source, installation: native)
            guard try await Self.capture(state, principal: principalID, on: transaction) == self else { throw RecoveryGateError.mismatch }
            try await verifyCreation(registration: installation.registrationID, retained: true, owner: owner, on: transaction)
            return state
        }
        try await verifyCreation(registration: installation.registrationID, retained: false, owner: owner, on: transaction)
        return nil
    }

    func replay(
        _ effect: RecoverySourceRetirementEffect,
        apply: Bool,
        principal: RecoveryMembershipRuntime.PrincipalResolver,
        on transaction: any Database,
        checkpoint: Bool = false
    ) async throws {
        let sql = try Self.sql(transaction)
        let state = try await replayState(principal, on: transaction)
        if apply {
            guard try await sql.raw("""
                SELECT id FROM audit_events WHERE id = \(bind: effect.auditID)
                    OR (action = \(bind: action.rawValue) AND participant_id = \(bind: participantID) AND target_id = \(bind: targetID))
                LIMIT 1
                """)
                .all().isEmpty else { throw RecoveryGateError.mismatch }
            if let state {
                guard !state.revoked else { throw RecoveryGateError.mismatch }
                let timestamp: SQLQueryString = """
                    (TIMESTAMPTZ 'epoch' + \(bind: effect.effectiveAtMicroseconds / 1_000_000)::bigint * INTERVAL '1 second'
                        + \(bind: effect.effectiveAtMicroseconds % 1_000_000)::bigint * INTERVAL '1 microsecond')
                    """
                if let installation {
                    try await sql.raw("""
                        UPDATE source_installations SET revoked_at = \(timestamp)
                        WHERE participant_id = \(bind: participantID) AND source_id = \(bind: sourceID)
                            AND registration_id = \(bind: installation.registrationID) AND revoked_at IS NULL
                        """)
                        .run()
                } else {
                    try await sql.raw("""
                        UPDATE source_bindings SET revoked_at = \(timestamp)
                        WHERE id = \(bind: sourceID) AND participant_id = \(bind: participantID) AND revoked_at IS NULL
                        """)
                        .run()
                }
            }
            let actor = AuditActor(issuer: "urn:trove:recovery", subject: "source-replay")
            let audit = event(context: .init(actor: actor, correlationID: effect.auditID), effective: effect.effectiveAtMicroseconds)
            try await AuditRepository.recordMutation(audit, on: transaction)
        }
        if let state {
            guard try await Self.time(state, revoked: true, on: transaction) == effect.effectiveAtMicroseconds else {
                throw RecoveryGateError.mismatch
            }
        }
        try await verifyReplayAudit(effect, originalAllowed: checkpoint, principal: principal, on: transaction)
    }

    private func verifyReplayAudit(
        _ effect: RecoverySourceRetirementEffect,
        originalAllowed: Bool,
        principal: RecoveryMembershipRuntime.PrincipalResolver,
        on transaction: any Database
    ) async throws {
        let sql = try Self.sql(transaction)
        let origin: SQLQueryString = originalAllowed ? "id = \(bind: effect.auditID) OR" : ""
        let rows = try await sql.raw("""
            SELECT id, actor_issuer, actor_subject, (action = \(bind: action.rawValue) AND scope_kind = 'participant_source' AND target_id = \(bind: targetID)
                AND participant_id IS NOT DISTINCT FROM \(bind: participantID)
                AND source_binding_id IS NOT DISTINCT FROM \(bind: sourceID) AND outcome = 'succeeded'
                AND target_version IS NOT DISTINCT FROM \(bind: version(effect.effectiveAtMicroseconds))
                AND (\(origin) (actor_issuer = 'urn:trove:recovery' AND actor_subject = 'source-replay'
                    AND correlation_id = \(bind: effect.auditID)))) AS matches
            FROM audit_events WHERE id = \(bind: effect.auditID) OR (
                action = \(bind: action.rawValue) AND participant_id = \(bind: participantID) AND target_id = \(bind: targetID)) LIMIT 2
            """)
            .all()
        guard rows.count == 1, let row = rows.first, try row.decode(column: "matches", as: Bool.self) else { throw RecoveryGateError.mismatch }
        if try row.decode(column: "id", as: UUID.self) == effect.auditID {
            let actor = try AuditActor(
                issuer: row.decode(column: "actor_issuer", as: String.self), subject: row.decode(column: "actor_subject", as: String.self)
            )
            guard originalAllowed, try await principal(actor, transaction) == principalID else { throw RecoveryGateError.mismatch }
        }
    }
}
